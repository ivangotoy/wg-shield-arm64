### Fork fixes after 2.10.1-ci34

* **Upstream 2.10.2, 2.11 and 2.12 are in** (their sections in the changelog): the tunnel waits during a phone call on the other SIM, the watchdog sleeps until something changes, only the module's own processes are stopped. With Google Pay around the tunnel on (the default here) a full check still runs every 10 s while the tunnel is up (Battery profile: while the screen is on)
* **Kill switch: the text a Wi-Fi sends about itself no longer takes that Wi-Fi out of the tunnel** - its DHCP domain could read like the properties of a mobile operator's special network, and apps bound to that Wi-Fi then went around the tunnel
* **The end of a pause is noticed within about 10 s once the phone is awake** - with the watchdog of 2.11 it could go on until the phone had been awake for the rest of it
* **The end of a call during a recovery, and an answer after one that had given up** - the watchdog acts on both as soon as its next check sees them
* **DNS through the tunnel** is set again when the phone's firewall refused it once
* **An AmneziaWG tunnel after another** no longer keeps values the new file leaves out
* **A burst of network changes no longer hides one** - when the system drops reports because there are too many, the watchdog now checks everything
* **Rule 5001, for the module's own lookups, no longer takes the lookups Android makes for apps** - with 1.1.1.1, 1.0.0.1 or 8.8.8.8 as the tunnel's DNS, lookups of apps could go out through your network by that rule; it now takes only queries without a network's mark
* **Kill switch: a network that comes while there is no default network yet stays in the tunnel** - the next check removed its rules again
* **A network change during a WebUI check is followed within a second or so after that check**, not up to 10 s later
* **Restart WG Shield keeps working after the manager app is closed** - the new watchdog belonged to the app's control group (cgroup) and could be stopped with it
* **Tunnel files with the WireGuard app's app list, or with AmneziaWG settings left empty, can be switched on** - the app list is ignored (the Log says so), an empty setting is left out (an empty `HeaderProtectionKey` is still refused at the import)
* **`PersistentKeepalive = 0` or `off` counts as not set (25 s is used)** - an idle tunnel was taken for dead, and with the kill switch off it never came up
* **A switch takes the new tunnel's `MTU`** - it kept the one of the tunnel before
* **A `.conf` file over 1 MB in Download is not read** - it is no tunnel, and a very large one could use up the phone's memory
