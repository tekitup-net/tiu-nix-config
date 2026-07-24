"""Bounded nftables helper with IPv6 /64 escalation for Fail2ban."""

import argparse
import ipaddress
import os
import sqlite3
import subprocess
import sys


TABLE = "f2b_sshd_prefix"
STATE = "/run/fail2ban/nftables-prefix.sqlite3"


def run_nft(*args, input_text=None, required=False, quiet=False):
    result = subprocess.run(
        ["nft", *args],
        check=False,
        input=input_text,
        text=True,
        capture_output=True,
    )
    if result.returncode == 0:
        return True

    message = result.stderr.strip() or result.stdout.strip()
    if required:
        raise RuntimeError("nftables setup failed: %s" % message)
    if not quiet:
        print("fail2ban-nft-prefix: nftables update failed: %s" % message, file=sys.stderr)
    return False


def add_element(set_name, address):
    return run_nft(
        "add",
        "element",
        "inet",
        TABLE,
        set_name,
        "{",
        address,
        "}",
    )


def delete_element(set_name, address):
    return run_nft(
        "delete",
        "element",
        "inet",
        TABLE,
        set_name,
        "{",
        address,
        "}",
        quiet=True,
    )


def replace_prefixes(prefixes):
    commands = ["flush set inet %s ipv6_prefix" % TABLE]
    if prefixes:
        commands.append(
            "add element inet %s ipv6_prefix { %s }"
            % (TABLE, ", ".join(sorted(prefixes)))
        )
    return run_nft("-f", "-", input_text="\n".join(commands) + "\n")


def connect(args):
    connection = sqlite3.connect(STATE, timeout=30)
    connection.execute("PRAGMA busy_timeout = 30000")
    connection.execute("PRAGMA journal_mode = DELETE")
    connection.execute("PRAGMA synchronous = NORMAL")
    connection.execute("PRAGMA max_page_count = %d" % args.max_state_pages)
    connection.execute(
        """
        CREATE TABLE IF NOT EXISTS bans (
            ip TEXT PRIMARY KEY,
            family INTEGER NOT NULL,
            prefix TEXT
        ) WITHOUT ROWID
        """
    )
    connection.execute(
        """
        CREATE INDEX IF NOT EXISTS bans_prefix
        ON bans (prefix)
        """
    )
    connection.execute(
        """
        CREATE TABLE IF NOT EXISTS prefixes (
            prefix TEXT PRIMARY KEY,
            aggregated INTEGER NOT NULL DEFAULT 0,
            active INTEGER NOT NULL DEFAULT 0
        ) WITHOUT ROWID
        """
    )
    connection.execute(
        """
        CREATE TABLE IF NOT EXISTS metadata (
            key TEXT PRIMARY KEY,
            value INTEGER NOT NULL
        ) WITHOUT ROWID
        """
    )
    connection.execute(
        "INSERT OR IGNORE INTO metadata (key, value) VALUES ('state_size', 0)"
    )
    connection.commit()
    return connection


def start(args):
    run_nft("delete", "table", "inet", TABLE, quiet=True)
    for suffix in ("", "-journal", "-shm", "-wal"):
        try:
            os.unlink(STATE + suffix)
        except FileNotFoundError:
            pass

    with connect(args):
        pass

    run_nft(
        "-f",
        "-",
        input_text="""
table inet %s {
    set ipv4_exact {
        type ipv4_addr
        size %d
    }
    set ipv6_exact {
        type ipv6_addr
        size %d
    }
    set ipv6_prefix {
        type ipv6_addr
        flags interval
        auto-merge
        size %d
    }
    chain input {
        type filter hook input priority -1; policy accept;
        tcp dport %d ip saddr @ipv4_exact reject with tcp reset
        tcp dport %d ip6 saddr @ipv6_exact reject with tcp reset
        tcp dport %d ip6 saddr @ipv6_prefix reject with tcp reset
    }
}
"""
        % (
            TABLE,
            args.max_exact,
            args.max_exact,
            args.max_prefix,
            args.port,
            args.port,
            args.port,
        ),
        required=True,
    )


def stop(_args):
    run_nft("delete", "table", "inet", TABLE, quiet=True)
    for suffix in ("", "-journal", "-shm", "-wal"):
        try:
            os.unlink(STATE + suffix)
        except FileNotFoundError:
            pass


def ban(args):
    address = ipaddress.ip_address(args.ip)
    address_text = str(address)
    family = address.version
    prefix = (
        str(ipaddress.IPv6Network((int(address), 64), strict=False))
        if family == 6
        else None
    )

    connection = connect(args)
    try:
        connection.execute("BEGIN IMMEDIATE")
        if connection.execute(
            "SELECT 1 FROM bans WHERE ip = ?", (address_text,)
        ).fetchone():
            connection.commit()
            return

        state_size = connection.execute(
            "SELECT value FROM metadata WHERE key = 'state_size'"
        ).fetchone()[0]
        if state_size >= args.max_state:
            print(
                "fail2ban-nft-prefix: state limit reached; leaving new ban unenforced",
                file=sys.stderr,
            )
            connection.commit()
            return

        connection.execute(
            "INSERT INTO bans (ip, family, prefix) VALUES (?, ?, ?)",
            (address_text, family, prefix),
        )
        connection.execute(
            "UPDATE metadata SET value = value + 1 WHERE key = 'state_size'"
        )

        if family == 4:
            add_element("ipv4_exact", address_text)
            connection.commit()
            return

        connection.execute(
            "INSERT OR IGNORE INTO prefixes (prefix) VALUES (?)", (prefix,)
        )
        connection.execute(
            "UPDATE prefixes SET active = active + 1 WHERE prefix = ?", (prefix,)
        )
        aggregated, count = connection.execute(
            "SELECT aggregated, active FROM prefixes WHERE prefix = ?", (prefix,)
        ).fetchone()

        if aggregated:
            connection.commit()
            return
        if count <= args.threshold:
            add_element("ipv6_exact", address_text)
            connection.commit()
            return
        if not add_element("ipv6_prefix", prefix):
            add_element("ipv6_exact", address_text)
            connection.commit()
            return

        connection.execute(
            "UPDATE prefixes SET aggregated = 1 WHERE prefix = ?", (prefix,)
        )
        for (member,) in connection.execute(
            "SELECT ip FROM bans WHERE prefix = ?", (prefix,)
        ):
            delete_element("ipv6_exact", member)
        print(
            "fail2ban-nft-prefix: escalated %s after %d active address bans"
            % (prefix, count),
            file=sys.stderr,
        )
        connection.commit()
    except Exception:
        connection.rollback()
        raise
    finally:
        connection.close()


def unban(args):
    address = ipaddress.ip_address(args.ip)
    address_text = str(address)
    connection = connect(args)
    try:
        connection.execute("BEGIN IMMEDIATE")
        row = connection.execute(
            "SELECT family, prefix FROM bans WHERE ip = ?", (address_text,)
        ).fetchone()
        if row is None:
            connection.commit()
            return

        family, prefix = row
        connection.execute("DELETE FROM bans WHERE ip = ?", (address_text,))
        connection.execute(
            "UPDATE metadata SET value = value - 1 WHERE key = 'state_size'"
        )
        if family == 4:
            delete_element("ipv4_exact", address_text)
            connection.commit()
            return

        connection.execute(
            "UPDATE prefixes SET active = active - 1 WHERE prefix = ?", (prefix,)
        )
        aggregated, count = connection.execute(
            "SELECT aggregated, active FROM prefixes WHERE prefix = ?", (prefix,)
        ).fetchone()

        if not aggregated:
            delete_element("ipv6_exact", address_text)
        elif count <= args.threshold:
            restored = []
            for (member,) in connection.execute(
                "SELECT ip FROM bans WHERE prefix = ?", (prefix,)
            ):
                if not add_element("ipv6_exact", member):
                    for restored_member in restored:
                        delete_element("ipv6_exact", restored_member)
                    connection.commit()
                    return
                restored.append(member)

            remaining_prefixes = [
                row[0]
                for row in connection.execute(
                    """
                    SELECT prefix FROM prefixes
                    WHERE aggregated = 1 AND prefix != ?
                    """,
                    (prefix,),
                )
            ]
            if not replace_prefixes(remaining_prefixes):
                for restored_member in restored:
                    delete_element("ipv6_exact", restored_member)
                connection.commit()
                return

            connection.execute(
                "UPDATE prefixes SET aggregated = 0 WHERE prefix = ?", (prefix,)
            )
            print(
                "fail2ban-nft-prefix: de-escalated %s at %d active address bans"
                % (prefix, count),
                file=sys.stderr,
            )

        if count == 0:
            connection.execute("DELETE FROM prefixes WHERE prefix = ?", (prefix,))
        connection.commit()
    except Exception:
        connection.rollback()
        raise
    finally:
        connection.close()


def parse_args():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=22)
    parser.add_argument("--threshold", type=int, default=256)
    parser.add_argument("--max-exact", type=int, default=65536)
    parser.add_argument("--max-prefix", type=int, default=4096)
    parser.add_argument("--max-state", type=int, default=262144)
    parser.add_argument("--max-state-pages", type=int, default=16384)
    parser.add_argument("command", choices=("start", "stop", "flush", "check", "ban", "unban"))
    parser.add_argument("ip", nargs="?")
    args = parser.parse_args()

    if not 1 <= args.port <= 65535:
        parser.error("port must be between 1 and 65535")
    if args.threshold < 1:
        parser.error("threshold must be positive")
    if args.max_exact < args.threshold:
        parser.error("max-exact must be at least threshold")
    if min(args.max_prefix, args.max_state, args.max_state_pages) < 1:
        parser.error("limits must be positive")
    if args.command in ("ban", "unban") and args.ip is None:
        parser.error("%s requires an IP address" % args.command)
    return args


def main():
    args = parse_args()
    if args.command in ("start", "flush"):
        start(args)
    elif args.command == "stop":
        stop(args)
    elif args.command == "check":
        if not run_nft("list", "table", "inet", TABLE, quiet=True):
            raise SystemExit(1)
    elif args.command == "ban":
        ban(args)
    else:
        unban(args)


if __name__ == "__main__":
    main()
