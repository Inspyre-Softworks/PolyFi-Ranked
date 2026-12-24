Floating IPv4 on Windows
========================

Use this feature when other LAN devices need one address for a service
on a laptop that switches between Ethernet and Wi-Fi. The two adapters
keep their DHCP leases. PolyFi assigns one extra private IPv4 address
to the preferred adapter. Existing connections may need to reconnect.

Prepare three addresses
-----------------------

Both adapters must use the same IPv4 subnet and gateway. Ask the network
administrator to reserve separate addresses for the two stable adapter
MACs. Choose a third unused host address outside the dynamic DHCP range.
Exclude that address from other assignments. A failed ping alone cannot
establish that an address is free.

Copy the example below into a local file named ``profile.json``. Replace
every example value using the router configuration and ``ipconfig /all``.
Use twelve hexadecimal digits per MAC without punctuation. A randomized
Wi-Fi MAC or a different USB Ethernet dongle can prevent a match.

.. literalinclude:: ../config/floating-ip.example.json
   :language: json

* ``address`` is the extra address clients use. It has no fixed MAC.
* ``prefix`` is the subnet prefix length, for example 24 for 255.255.255.0.
* ``gateway`` is the IPv4 default gateway for the LAN.
* ``ethernet`` and ``wifi`` each contain the adapter MAC and reserved IP.

Keep personal profiles out of source control. Use local DNS to publish a
single A record for the extra address after testing it. Give the two DHCP
reservations separate hostnames. Record the previous DNS setting for rollback.

Preview and enable
------------------

These examples use the Windows installer console. For a Python installation,
replace ``polyfi-ranked-console.exe`` with ``polyfi-ranked``. Run from the
directory containing the profile.

.. code-block:: powershell

   polyfi-ranked-console.exe windows floating-ip check --profile .\profile.json

Check prints the local adapters and preferred match without changing
network settings. A blank preference means no adapter qualifies. It does
not test whether another machine owns the address. Resolve conflicts
before proceeding. In an administrator terminal run

.. code-block:: powershell

   polyfi-ranked-console.exe windows floating-ip install --profile .\profile.json
   polyfi-ranked-console.exe windows floating-ip status

Installation copies the script and profile into
``%ProgramFiles%\PolyFi-Ranked-FloatingIPv4`` and registers the
``PolyFi-Ranked-FloatingIPv4`` SYSTEM task. It starts immediately and at
boot, including on battery. The task runs independently of the tray.
The helper does not change DNS, firewall rules, route metrics or IPv6.

Verify from a second device
---------------------------

Test by IP first, then by name. Open the actual application from another
LAN client for each row. Use a fresh connection after every change.

=========================  ==========================================
Eligible adapters          Expected result
=========================  ==========================================
Ethernet and Wi-Fi         Ethernet owns the extra address
Wi-Fi only                 Wi-Fi takes over after its lease is ready
Ethernet reconnected       The address moves back to Ethernet
Neither                    The helper withdraws the address
=========================  ==========================================

Check again after two minutes and at the next reboot. The helper polls
every two seconds and requires a matching MAC, preferred DHCP lease,
prefix and gateway. It uses a temporary SkipAsSource address with a
renewable 120-second lifetime. Windows handles duplicate detection and
neighbor updates. A network match does not prove service availability.

Troubleshooting and removal
---------------------------

* **No match.** Compare the check output with both router leases.
  Ethernet modes that disconnect or disable Wi-Fi can delay takeover.
* **Address pending.** Look for ``DAD=4`` (preferred) and an active entry
  in ``state.log`` in the helper directory. If Windows reports a duplicate,
  monitoring stops. Resolve ownership before reinstalling.
* **IP works but the name fails.** Query the LAN DNS server directly.
  Check for stale records, cached answers or multicast handling of .local.
* **IP fails remotely.** Verify the service listens on the floating IP
  or appropriate LAN interfaces. Check the relevant application firewall
  rule and allow time for neighboring devices to update their ARP caches.

To roll back, restore the old DNS record and run this as administrator
before uninstalling PolyFi. For a profile change or helper upgrade,
remove the task, then install again with the reviewed profile.

.. code-block:: powershell

   polyfi-ranked-console.exe windows floating-ip remove

Verify that the task and secondary address are gone and that the original
DHCP lease still works. Keep your own copy of the profile for reinstalling.
