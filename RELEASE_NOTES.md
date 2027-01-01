### Fork fixes after 2.12-ci35

* **Kill switch: IPv6 that an app binds to a network's interface by name is blocked** - with a tunnel that carries IPv6 it went out through that network, past the tunnel (new rule 5023). The devices of your own Wi-Fi stay reachable. IPv4 bound this way still goes past the tunnel, no routing rule can stop it (README, Notes)
* **Kill switch: a network that comes up while the WebUI runs a check stays in the tunnel** - that check took it out again until the next one. While the watchdog's own check runs, a new network is still outside until that check ends
* **Kill switch: the text a Wi-Fi sends about itself no longer decides what your mobile data is** - its DHCP domain could also pass for the properties of another network, and apps bound to mobile data then went around the tunnel
* **A key is no longer quoted in an error** - when a lost line break put it on the `Address` or `Endpoint` line, or when `wg` or `awg` refused a line with a `'` in it, the key stood in the message or the Log. An older log can still hold one: **Clear** in the Log tab empties it
* **A file whose `I1`-`I5` have more than 3500 characters together is refused** at the import and the restore - `awg` can write past its memory with it. Tunnels that are already stored are not checked
* **Backup: a folder with the name of the backup zip is an error** - it said "saved", but the zip with your keys was left inside that folder, hidden. Opening the Tunnels tab or a new backup now deletes it there: if you have such a folder, move that zip out before the update
* **Backup: the card and the Log say when the file was changed since it was saved here** - apps with access to all files can change it. It can still be restored. A backup of an older version, or from before the module was removed and installed again, is not checked until you save it again
* **README and Help** - how often the watchdog checks and what wakes it, and what is direct for a moment after you leave a trusted Wi-Fi
