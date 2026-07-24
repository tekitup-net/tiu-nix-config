"""Bounded nftables action with IPv6 /64 escalation for Fail2ban."""

from collections import defaultdict
import ipaddress
import subprocess

from fail2ban.server.action import ActionBase


class NftablesPrefixAction(ActionBase):
    def __init__(
        self,
        jail,
        name,
        port="22",
        threshold="256",
        max_exact="65536",
        max_prefix="4096",
    ):
        super().__init__(jail, name)
        self.port = int(port)
        self.threshold = int(threshold)
        self.max_exact = int(max_exact)
        self.max_prefix = int(max_prefix)
        self.table = "f2b_sshd_prefix"
        self._ipv4_members = set()
        self._members = defaultdict(set)
        self._aggregated = set()

        if not 1 <= self.port <= 65535:
            raise ValueError("port must be between 1 and 65535")
        if self.threshold < 1:
            raise ValueError("threshold must be positive")
        if self.max_exact < self.threshold:
            raise ValueError("max_exact must be at least threshold")
        if self.max_prefix < 1:
            raise ValueError("max_prefix must be positive")

    def _run(self, *args, input_text=None, required=False, quiet=False):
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
            self._logSys.warning("nftables update failed: %s", message)
        return False

    def _add(self, set_name, address):
        return self._run(
            "add",
            "element",
            "inet",
            self.table,
            set_name,
            "{",
            address,
            "}",
        )

    def _delete(self, set_name, address, quiet=False):
        return self._run(
            "delete",
            "element",
            "inet",
            self.table,
            set_name,
            "{",
            address,
            "}",
            quiet=quiet,
        )

    def _replace_prefixes(self, prefixes):
        commands = [
            "flush set inet %s ipv6_prefix" % self.table,
        ]
        if prefixes:
            commands.append(
                "add element inet %s ipv6_prefix { %s }"
                % (self.table, ", ".join(map(str, sorted(prefixes))))
            )
        return self._run(
            "-f",
            "-",
            input_text="\n".join(commands) + "\n",
        )

    @staticmethod
    def _prefix(address):
        return ipaddress.IPv6Network((int(address), 64), strict=False)

    def start(self):
        self._run("delete", "table", "inet", self.table, quiet=True)
        self._run(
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
                self.table,
                self.max_exact,
                self.max_exact,
                self.max_prefix,
                self.port,
                self.port,
                self.port,
            ),
            required=True,
        )

    def stop(self):
        self._run("delete", "table", "inet", self.table, quiet=True)
        self._ipv4_members.clear()
        self._members.clear()
        self._aggregated.clear()

    def ban(self, aInfo):
        address = ipaddress.ip_address(str(aInfo["ip"]))
        if isinstance(address, ipaddress.IPv4Address):
            if address not in self._ipv4_members:
                if self._add("ipv4_exact", str(address)):
                    self._ipv4_members.add(address)
            return

        prefix = self._prefix(address)
        members = self._members[prefix]
        is_new = address not in members
        members.add(address)

        if prefix in self._aggregated:
            return
        if len(members) <= self.threshold:
            if is_new:
                self._add("ipv6_exact", str(address))
            return

        if not self._add("ipv6_prefix", str(prefix)):
            if is_new:
                self._add("ipv6_exact", str(address))
            return

        self._aggregated.add(prefix)
        for member in members:
            self._delete("ipv6_exact", str(member), quiet=True)
        self._logSys.notice(
            "Escalated %s after %d active address bans", prefix, len(members)
        )

    def unban(self, aInfo):
        address = ipaddress.ip_address(str(aInfo["ip"]))
        if isinstance(address, ipaddress.IPv4Address):
            if address in self._ipv4_members:
                self._delete("ipv4_exact", str(address), quiet=True)
                self._ipv4_members.discard(address)
            return

        prefix = self._prefix(address)
        members = self._members.get(prefix)
        if members is None:
            self._delete("ipv6_exact", str(address), quiet=True)
            return

        members.discard(address)
        if prefix not in self._aggregated:
            self._delete("ipv6_exact", str(address), quiet=True)
        elif len(members) <= self.threshold:
            restored = []
            for member in members:
                if not self._add("ipv6_exact", str(member)):
                    for restored_member in restored:
                        self._delete("ipv6_exact", restored_member, quiet=True)
                    return
                restored.append(str(member))

            remaining_prefixes = self._aggregated - {prefix}
            if not self._replace_prefixes(remaining_prefixes):
                for restored_member in restored:
                    self._delete("ipv6_exact", restored_member, quiet=True)
                return

            self._aggregated.remove(prefix)
            self._logSys.notice(
                "De-escalated %s at %d active address bans", prefix, len(members)
            )

        if not members:
            self._members.pop(prefix, None)


Action = NftablesPrefixAction
