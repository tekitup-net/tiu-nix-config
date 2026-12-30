"""python3 provision [--dry-run]

Give each student who signs in to the panel their VM: the one they have, or a new one with the system and the
size they choose there. Erase and make again, delete, or change the size of the VM of those who ask for it.
Let two VMs through the firewall when both owners want it. Make the VMs of the CI runners.

To read the code: service.py is the loop, and settings.py says what a VM is made of.
"""

import logging
import sys

import service

logging.basicConfig(level=logging.INFO, format="%(message)s", stream=sys.stdout)
service.main(dry_run="--dry-run" in sys.argv[1:])
