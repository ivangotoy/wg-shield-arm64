# Changelog

## 2.12

WG Shield stops only its own processes.

* **Fixed: restarting or stopping the watchdog could stop a process of another program** - Android gives the number of an ended process to another program, and WG Shield 2.11 trusted some of its old numbers. Now every process is checked before it is stopped: it must have been started by WG Shield. The tunnel and the kill switch were not affected
* **Fixed: another module's watchdog could be taken for WG Shield's own** in the status and by **Restart WG Shield**
* **Fixed: a network change could be noticed late** if it came in the short moment in which the module was starting its network watcher again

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

### Fork fixes after 2.12-ci35

* **Kill switch: IPv6 that an app binds to a network's interface by name is blocked** - with a tunnel that carries IPv6 it went out through that network, past the tunnel (new rule 5023). The devices of your own Wi-Fi stay reachable. IPv4 bound this way still goes past the tunnel, no routing rule can stop it (README, Notes)
* **Kill switch: a network that comes up while the WebUI runs a check stays in the tunnel** - that check took it out again until the next one. While the watchdog's own check runs, a new network is still outside until that check ends
* **Kill switch: the text a Wi-Fi sends about itself no longer decides what your mobile data is** - its DHCP domain could also pass for the properties of another network, and apps bound to mobile data then went around the tunnel
* **A key is no longer quoted in an error** - when a lost line break put it on the `Address` or `Endpoint` line, or when `wg` or `awg` refused a line with a `'` in it, the key stood in the message or the Log. An older log can still hold one: **Clear** in the Log tab empties it
* **A file whose `I1`-`I5` have more than 3500 characters together is refused** at the import and the restore - `awg` can write past its memory with it. Tunnels that are already stored are not checked
* **Backup: a folder with the name of the backup zip is an error** - it said "saved", but the zip with your keys was left inside that folder, hidden. Opening the Tunnels tab or a new backup now deletes it there: if you have such a folder, move that zip out before the update
* **Backup: the card and the Log say when the file was changed since it was saved here** - apps with access to all files can change it. It can still be restored. A backup of an older version, or from before the module was removed and installed again, is not checked until you save it again
* **README and Help** - how often the watchdog checks and what wakes it, and what is direct for a moment after you leave a trusted Wi-Fi

---

## 2.11

WG Shield now sleeps while nothing changes.

* **Far less CPU in the background** - up to 2.10.2 the module checked everything every 10 seconds. Now the system tells it when something changed (network, routing rules, DNS redirect, settings, screen) and it sleeps in between; a full check still runs every 15 minutes, and every few seconds while the tunnel is not up. On the test phone its use went from about 4.3 % of one CPU core to 0.3-0.4 %
* **Internet is back sooner after a time without any network** - the module no longer waits for a ping that cannot be answered, and it does not restart a healthy tunnel for it. On the test phone traffic runs again less than 4 seconds after Wi-Fi is switched on
* **Recovery ends with the first answer** - while a tunnel is being recovered it is pinged every 2 seconds, so no second restart is started for a tunnel that works again
* **The open WebUI needs less CPU** - while the tunnel is up it reads only the numbers that change
* **Restart WG Shield** starts the watchdog the same light way as at boot
* **Dashboard > Watchdog > Mode** shows whether the module acts on changes. Where the phone does not report them, it checks every 10 seconds as before (`ctl.sh poll`: `watch=events` or `watch=timer`)
* **Status file for other modules** - rewritten when something changed, not every 10 seconds: `handshake_age`, `rx`, `tx` and `updated` can be minutes old, `ctl.sh status` refreshes them
* README and Help: how the watchdog works now

---

## 2.10.2

A phone call on the other SIM no longer upsets the tunnel.

* **Calls with two SIMs: the tunnel waits instead of being changed** - on many phones a call on the SIM that does not carry the mobile data stops the data until you hang up. WG Shield took that for a dead tunnel: it restarted it, switched to another tunnel with *Auto-switch* on, and showed a notification. Now it sees that Android has suspended mobile data and waits: no restart, no switch, no notification, and the same tunnel goes on after the call
* **WebUI and manager line say what is going on** - *Mobile data paused by the phone (a call?)*, state *Waiting* (status key `reason=suspended`). A speed test is refused during that time, so no server gets a false "no handshake"
* **No false "routing rules were changed by someone else"** in the log when Wi-Fi goes: Android drops the network's name a moment before its rules, and the same rule then looked different
* **Restart WG Shield no longer answers "busy" for no reason** - stopping the watchdog at the wrong instant could leave its lock behind for up to 30 seconds
* Help: what happens to mobile data during a phone call, and what helps

---

## 2.10.1

Fixes after 2.10 - by [ivangotoy](https://github.com/ivangotoy) (PR #6).

* **Google Pay: the tunnel follows a network change at once** - the payment-server lookup ran before the routing moved to the new network and waited its full deadline through a dead tunnel, so after Wi-Fi went the phone had no internet for several seconds (Android's Private DNS check of mobile data could fail in that gap). The lookup now runs after the routing is updated
* **Google Pay around the tunnel works in a second user or second space too** - rule 5015 is made for Play services' uid in every user, not only the main user's
* **The hotel / airport login page opens in a second user or second space too**, and **only the system's login app stays outside the tunnel** - rule 5014 takes the login app's uid of every user, and only from system packages, so an installed app named like it gets no exemption
* **A host-name server's lookup takes only a real IPv4 address** - a dotted token in the DNS answer that is no address (for example a CNAME to `999.999.999.999`) is no longer used as the endpoint
* **Deleting the tunnel a recovery switched away from keeps the kill switch** - the recovery no longer goes back to a tunnel that was deleted meanwhile
* **A tunnel imported again must answer a ping itself before missing answers count** - the "answered a ping" mark belonged to the old file's server; it is dropped on import and set only for the file that is loaded
* **Pause lasts the minutes asked for, also when the module was busy** - the wait for the lock no longer overwrites the minutes
* **Clear all and Delete also remove the key copies a stopped command left** in `state/` (an import, backup, restore or tunnel load stopped midway)
* **Backup: an app cannot run a command as root through the backup folder** - the zip's entry list is kept in the module's own folder, not next to the zip in shared storage
* **Import: two files that come out with the same tunnel name no longer replace each other** - the later one is skipped and the reason is logged
* **A tunnel file with a `;` comment line can be switched on**, and **a comment after a value (`Key = value # note`) is read like `wg` reads it** - import, the tunnel load and the speed test take the value without the comment
* **Speed test: a tunnel switched on during the test is not loaded a second time with its key**, and **a tunnel imported again on another server while a test runs loses the old server's result**
* **Send a test notification no longer reports a failure for a notification that was shown** - it goes by the post's own result, not by the last log line
* **Log: a restore writes one line** with the two counts only
* **No extra work per check with Google Pay around the tunnel off** - the second pass over the routing rules after the payment-server lookup runs only when the setting is on
* **No routing rule left behind when a network goes** - Android drops a network's table name a moment before its rules; a rule written with that name stopped the whole update, so a rule of the old Wi-Fi stayed until a reboot and every later network change logged a "rules check" warning. A table is now used by its number only, a gone name is never written, and removing old rules no longer depends on it
* **WebUI: a long message wraps** instead of being cut off with "..."
* **WebUI: the error banner, the route picture and the message after switching a tunnel on say in words why it is not up** (an invalid tunnel file and what is wrong with it, *no answer*, *no network*)
* **WebUI: an import that skips a file names the first skipped file and the reason**
* **WebUI: Copy report says "Report copied" only when it was copied**
* **WebUI: Log Clear confirms even when the lines cannot be read again at once**, and a log read that gets no answer keeps what is shown
* README and Help: every reason for *Error* is named; what rule 5000 sends outside the tunnel (every connection to the tunnel server's own address); *Kill switch on error* names Google Pay around the tunnel
* `.gitignore`: the binaries and downloaded sources of `build.sh`

### Fork fixes after 2.10-ci25

* **WebUI: the banner shows a long message whole** - it was cut to one line with *...*, so the reason of an error (e.g. *the server address is IPv6 - this network has no IPv6, or IPv6 is off on this phone*) or a recovery step ended mid-sentence on a phone. It now wraps over more lines, as the message at the bottom does since 2.10.1
* **Report (`ctl.sh diag`, Copy report): the speed test's rules and Google Pay** - *our rules* listed only 5000-5099, so rules 4990 / 4991 of a running speed test (or of a stopped one before the next check removes them) never showed. They are listed now, IPv4 and IPv6. A new part *Google Pay* gives Play services' uids and the payment server's addresses the last lookups found (rule 5015 is made from them), or why there are none

### Fork fixes after 2.10.1-ci26

* **Help: rule 5016 in the list of what stays outside the tunnel** - *Limits* → *No per-app bypass* named every exception but Android's Private DNS to a private address on a Wi-Fi (rule 5016); it is named now, as in section 3

### Fork fixes after 2.10.1-ci27

* **WebUI: a switch or *Check every* no longer makes the last tapped button pulse** - an action marks the button tapped for it as working (it pulses and takes no taps until the action ends); a switch or the select has no button, so the last button tapped before it (a tab, for example) was marked instead and could not be tapped meanwhile. Now only the button of that tap is marked

### Fork fixes after 2.10.1-ci28

* **The manager's module card and Action button say in words why the tunnel is not up** - they showed the status token (*Error: endpoint_needs_ipv6*, *State: down no_network*, *State: paused android_vpn*). They now say it in words, an error in the WebUI's words: *Error: the tunnel file is missing · direct connection* on the card; *Error: …*, *Tunnel down: no network* or *Paused: another VPN is active* after the Action button. An invalid tunnel file keeps what is wrong with it

### Fork fixes after 2.10.1-ci29

* **Help: the AmneziaWG error is quoted as the WebUI and the manager show it** - *AmneziaWG tunnel shows an error* quoted *this kernel has no AmneziaWG*, a text the WebUI banner and the module card never show (they say *no AmneziaWG in this kernel*). Help now names that text first and the Action button's message second

### Fork fixes after 2.10.1-ci30

* **The manager's module card and Action button say what a connecting tunnel waits for** - both said only *Connecting* while the phone had no network yet or the server's host name was being looked up, so either looked like a slow handshake. The card now shows *No network yet · NAME starts when one is up* or *Looking up vpn.example.com · NAME*, the Action button *Connecting: no network yet - NAME starts when one is up* or *Connecting: looking up vpn.example.com for NAME - …*, as the WebUI's banner says it
* **The manager's module card says why the tunnel is down** - it showed *Tunnel down · internet blocked (kill switch)* without the reason the Action button and the WebUI's route picture name. It now reads *Tunnel down: no network · …*, *Tunnel down: no answer · …* or *Tunnel down: no handshake · …*
* **Trusted Wi-Fi: the tunnel turns itself off on Wi-Fi networks you name** (`ctl.sh trust add|del <name>`, `ctl.sh trust list`) - on the default network's Wi-Fi with that exact name the state is *paused* with the new reason *trusted_wifi* (status key `trusted_wifi=`): direct connection, no kill switch, none of the module's rules or routes left. Any other network brings the tunnel back through the watchdog's usual network-change path. The name comes from `cmd wifi status` (Android 12 and newer); an unknown name, another default network or no answer within 3 s keeps the tunnel on. The card, the Action button and the WebUI banner say *Off on trusted Wi-Fi NAME*; the report shows only how many names there are. Off until a name is added
* **WebUI: Settings → Trusted Wi-Fi** - the names are listed (any text, escaped), *Add* takes a typed name and *✕* removes one (tap twice); the name goes to `ctl.sh trust` quoted as one word, so quotes, `$`, backquotes, `;` and spaces in a Wi-Fi name stay part of it. `ctl.sh poll` gives the names as `tw=<hex of the bytes>`

### Fork fixes after 2.10.1-ci31

* **Trusted Wi-Fi counts at once after a reboot** - the cache of a "not trusted" answer kept the uptime it was made at; after a reboot that time lay ahead, so on a trusted Wi-Fi the tunnel stayed on until the uptime passed it. Boot now drops the cache with the other runtime state
* **Trusted Wi-Fi: a name that is no UTF-8 reaches the WebUI as its hex alone** - with GNU sed in a UTF-8 locale the WebUI's list got the hex followed by the name's raw bytes
* **Backup: opening the Tunnels tab during a backup no longer breaks it**, and **deleting the backup during one no longer gets undone** - backup info cleaned up the backup's half-written temp zip (the backup then failed with *did not check out*), and a delete ran without the lock, so the backup's last step put the zip back. Backup info cleans up only when no backup runs; delete waits for a running backup and answers *busy*
* **Speed test: tunnel names that look like numbers are kept apart** - the auto-switch order gave tunnel *100* the result of tunnel *1e2* and tunnel *1* that of *01*, and importing tunnel *1* on another server dropped *01* from its result
* README and Help: the files tables list `trusted_wifi`

### Fork fixes after 2.10.1-ci32

* **The manager's module card says when a pause ends** - *Paused until 14:35 · direct connection*, and *Paused until tomorrow 14:35* when it ends after midnight. The time is worked out once when the pause starts, so the card is not rewritten at every check; before the phone's clock is set it shows no time, as before

### Fork fixes after 2.10.1-ci33

* **The module card's pause end is the time alone** - *Paused until 02:00 · direct connection* also for a pause that ends after midnight; the word *tomorrow* stayed on the card after midnight had passed
* **The manager's update dialog shows only this release's notes** - `update.json` names `RELEASE_NOTES.md`, which each release writes with its own section of this changelog, instead of the whole changelog

---

## 2.10

Google Pay with the tunnel on (opt-in), bounded host-name lookups, speed test fixes - by [ivangotoy](https://github.com/ivangotoy) (PR #5).

* **Google Pay can work with the tunnel on (opt-in)** - Google's payment server refuses Play services' requests from a VPN server ("Request Failed" when adding a card or money). The new setting *Google Pay around the tunnel* (Settings, or `ctl.sh set gpay 1`; status key `gpay=`) lets only Google Play services' connections to `payments-pa.googleapis.com` go out directly (rule 5015); everything else stays in the tunnel. Google then sees your real address for those connections. The addresses are looked up through Android's resolver and kept for 24 hours. **Off by default** - turn it on only if Google Pay fails
* **Google Pay: the address lookup needs no busybox `timeout`** and cannot hold the watchdog's lock for long; a round of lookups shares a 6 s deadline
* **Google Pay: Play services installed later is found** - "not installed" is asked again every 10 minutes instead of only at boot
* **Google Pay: IPv4 and IPv6 lookups** ask ping for the right address family; on an IPv6 tunnel over a network without IPv6, Play services' IPv6 to those addresses is refused so it takes IPv4
* **Google Pay: the 24-hour window also holds while no lookup runs** (tunnel down or screen off)
* **Google Pay: the tunnel follows a network change at once** - the payment-server lookup ran before the routing moved to the new network and waited its full 6 s through a dead tunnel, so after Wi-Fi went the phone had no internet for about 7 s; Android's Private DNS check of mobile data fell into that gap and failed ("Private DNS server cannot be accessed"). The lookup now runs after the routing is updated
* **No rule 5001 of a killed host-name lookup stays behind** - the next check removes it
* **Restart during a lookup leaves nothing running** - the watchdog stops the lookup's ping, removes its temp files and releases the lock when it gets a TERM
* **A host-name lookup round stays within 18 seconds**, shared among the resolvers, so commands no longer answer *busy - try again* while resolvers do not answer
* **One round of host-name lookups per check** - a failed lookup is not repeated in the same check
* **Switching on a host-name tunnel waits one round of lookups, not six** - `up`, *Resume* and *Restart* stop waiting for the first handshake after 6 seconds too
* **Pause and Resume wait for the lock first**, so *busy* means nothing changed; a saved switch or resume says the watchdog applies it at its next check
* **A restart that finds the module busy starts the watchdog again** and says the tunnel was not rebuilt
* **The log says why a host name cannot be looked up** (no busybox, or no `nslookup` / `timeout` applet)
* **Speed test: a server's result counts for all its tunnels**, also when only some of them were in the tested box
* **Speed test: the results merge reads a file without a final line break**
* **Speed test: two tests started at the same moment no longer run together** - a lock without its pid yet counts as busy
* **Speed test: the log says when a host name was not looked up** because the lock was busy
* **Speed test: a tunnel imported again on another server** drops its old result
* **WebUI: a speed test of a big box is not reported as failed** - the page waits about a minute per tunnel, at least 5 minutes
* README and Help: what Google Pay around the tunnel sends outside the tunnel, the speed test's DNS lookup, *Check every: Off* (with Google Pay around the tunnel on, its lookup still pings), and rule 5001 in the rule tables

### Fork fixes after 2.10

* **Google Pay around the tunnel stays on by default in this fork** - upstream 2.10 turns it off by default; the fork's releases have had it on since 2.9.4-ci8, so an update keeps Google Pay working as before. Turn it off in Settings (*Google Pay around the tunnel*) or with `ctl.sh set gpay 0`; a `settings.conf` without a `GPAY=` line, and a status without the `gpay=` key in the WebUI, count as on
* **Release pipeline: a release never goes out with a versionCode the updater would not offer** - the versionCode came only from main's `module.prop` plus the offset; a merge or a hand edit that lowered it (upstream 2.10's `module.prop` says 20, the fork's last release 26) would have published an update no installed module is offered, and a release whose `update.json` commit was refused left the next one with the same number. The release now reads the last released versionCode first (main's `update.json` and the published releases) and goes one above it when needed; an `update.json` or release list it cannot read stops the run before anything is published

### Fork fixes after 2.10-ci11

* **Clear all and Delete also remove the key copies a stopped command left** - an import, backup, restore or tunnel load that was stopped midway leaves a copy of the keys it was handling in `state/` (`import.<pid>`, `bk.<pid>`, `bkv.<pid>`, `restore.<pid>`, `setconf.<pid>`) or in `tunnels/` (`<name>.conf.tmp.<pid>`); only the next boot removed them, so *Clear all* ("with their keys") and *Delete* left them in place. Both now remove such copies; a tunnel whose name looks like a temp file is kept

### Fork fixes after 2.10-ci12

* **A host-name server's lookup takes only a real IPv4 address** - the answer of the plain DNS lookup outside the tunnel was read for the first dotted number after `Name:`. An A reply that holds an AAAA record and a CNAME to a name of four number labels (`999.999.999.999`), which anyone on the network can send, was taken as the server's address and passed as is to the endpoint rule, the tunnel's Endpoint, the re-lookup and the speed test. Such an answer now counts as no answer: the next resolver is asked, and the tunnel keeps waiting for a lookup (*Looking up ...*)

### Fork fixes after 2.10-ci13

* **Only the system's login app stays outside the tunnel, not any app named like it** - the hotel / airport login page's exemption (rule 5014) took the uid of every installed package whose name contains `captiveportal`. An app installed under such a name had its traffic on Wi-Fi sent outside the tunnel, also with the kill switch on. Now only system packages are taken (`pm list packages -U -s`)
* **Log: Clear confirms even when the lines cannot be read again at once** - after a successful *Clear*, the page read the log again and only then said *Log cleared*. When that read got no answer, the page said nothing and kept showing the deleted lines until the next read 6 s later. Now the old lines go and *Log cleared* is shown at once; a read of the log that gets no answer keeps what is shown
* **Help and README: what rule 5000 sends outside the tunnel** - the texts said it carries the tunnel's own encrypted packets and that everything else goes through the tunnel apart from the listed exceptions. The rule works by address (`to <server address>`, no port, no app), so any app's connection to the tunnel server's own address goes out through the network too. The rule rows in Help and the README, Help's *No per-app bypass* note, the README's networks line and its note on IPv6 endpoints now say so, and the README's line on the speed test's rule 4990, which works the same way

### Fork fixes after 2.10-ci14

* **Help: the list of what goes out on the network itself names rule 5000** - Help's *Every network* section listed Android's network check, the login page and Google Pay's server as what "always" goes out on the network itself. Rule 5000 sends every connection to the tunnel server's own address out that way too (the tunnel's packets and any app's); the list now names it
* **Help: *Kill switch on error* names Google Pay around the tunnel** - the setting's text listed what still works while it blocks and said "everything else is blocked". Play services' connections to Google Pay's server (rule 5015) stay outside the tunnel then too while *Google Pay around the tunnel* is on, as Help's Google Pay section says; the *Kill switch on error* text now says so as well

### Fork fixes after 2.10-ci15

* **Send a test notification no longer reports a failure for a notification that was shown** - the command judged the post by the last line of the log; a line the watchdog wrote in between made it answer *could not be posted*. It now goes by the post's own result
* **A tunnel file with a `;` comment line can be switched on** - import reads a line starting with `;` as a comment, but the tunnel load passed it on to `wg` / `awg`, and `wg` refuses such a line ("Line unrecognized"): the tunnel showed *Error* (the tunnel file was refused). Such lines are now left out of what the tool gets, also for the speed test
* **A tunnel file with a comment after a value imports** - `wg` reads `Key = value # note` as the value alone, but import kept the comment in the value and skipped the file (a bad endpoint, a key that is not 44 characters, no `0.0.0.0/0`). Import now reads such a line the way `wg` does; a `[Peer] # note` line still gets the 25 s keepalive, and the speed test still sees two such files with one key as the same key
* **README, Help and the WebUI: every reason for *Error* is named** - the lists of why a tunnel cannot be built left out an IPv6 server address while the network has no IPv6 or IPv6 is off on the phone (`endpoint_needs_ipv6`, direct connection unless *Kill switch on error* is on), and some also a file that is no longer valid, a missing `wg` / `awg` tool, a kernel without WireGuard and an AmneziaWG tunnel on a kernel without AmneziaWG. The README's *States* table, Help's states table and *Kill switch on error* text, and the setting's text in the WebUI now name them all
* **WebUI: Copy report says "Report copied" only when it was copied** - in a WebView without the clipboard API, the page said *Report copied* whenever the copy did not throw, also when it reported failure. It now says *Copy failed - select the text by hand* then, as Help's COPY buttons already do

### Fork fixes after 2.10-ci16

* **Pause lasts the minutes asked for, also when the module was busy** - `ctl.sh pause <minutes>` (and *Pause* in the WebUI) kept the minutes in a variable that the wait for the watchdog's lock reused: when another command had just taken the lock and not yet written its process id, the pause was set from a file time instead and the tunnel stayed paused (direct connection) far longer than asked. The lock no longer touches the caller's variables

### Fork fixes after 2.10-ci17

* **Deleting the tunnel a recovery switched away from keeps the kill switch** - with *Auto-switch* on, a recovery that had moved from tunnel A to tunnel B went back to A when nothing helped, also when A had been deleted meanwhile: the module turned to the missing tunnel, ended in *Error* (`tunnel_missing`) and, unless *Kill switch on error* was on, gave a direct connection. Deleting a tunnel now ends a recovery that started from it; the next one starts from the tunnel that is on
* **A tunnel imported again must answer a ping itself before missing answers count** - the checks treat "no answer through the tunnel" as dead only for a tunnel that has answered a ping since boot (a server that drops pings is judged by its handshakes alone). That mark stayed with the name: a tunnel imported again on another server that drops pings was taken for dead although it worked, restarted and, with the kill switch on, left blocking until the next boot. Importing or restoring a tunnel now clears the mark
* **The hotel / airport login page opens in a second user or second space too** - Android opens the captive portal login in the user in front, with that user's own uid, and `pm` lists the app's uid of every user. Only the first one (the main user's) got rule 5014, so with the kill switch on the login page of a second user stayed in the tunnel and could not load. Every user's uid of the login app now gets the rule
* **Google Pay around the tunnel works in a second user or second space too** - Play services of each user runs with its own uid, and rule 5015 was made only for the main user's: Google Pay of another user went through the tunnel and could be refused. Rule 5015 is now made for Play services' uid in every user it is installed in

### Fork fixes after 2.10-ci18

* **A tunnel imported again must answer a ping itself, also when the check runs before it is loaded** - importing the tunnel that is on under its name cleared its "answered a ping" mark, but the file is loaded only at the next check of the watchdog (up to 10 s later). A ping check in between still went through the old server, which answered, and marked the name again: the new server, if it drops pings, was taken for dead although it worked, restarted and, with the kill switch on, left blocking. A ping answer now counts only for the tunnel load it went through - not for a file imported again and not loaded yet, and not for a tunnel loaded while the ping ran (the WebUI's refresh can load it)
* **Speed test: a tunnel switched on during the test is not loaded a second time with its key** - the test read which tunnel is on (its address and key) once at its start. A tunnel switched on while it ran (in the WebUI, or by the auto-switch) was then measured on the test's own interface with the same key as the running tunnel, which makes the server drop one of them, and the address of the tunnel that was on before was measured through the new one. The tunnel that is on is now read again for every server address

### Fork fixes after 2.10-ci19

* **Speed test: a tunnel imported again on another server while a test runs loses the old server's result** - an import (or a restore) during a speed test left the result alone and the test was to take care of it when it ended, but it never did: the tunnel stayed named on its old server's result, which the WebUI showed and the auto-switch ranked it by, and when it was one of the tested box's tunnels and not measured yet, its new file was loaded on the test interface against the old server address and that result was credited to the other tunnels there. A tunnel imported again on another server meanwhile is now left out of its old address's measurement, an address left without tunnels is not measured, and the test drops such a tunnel's old result when it saves its own

### Fork fixes after 2.10-ci20

* **Backup: an app cannot run a command as root through the backup folder** - while a backup was written, its list of entries lay next to the zip in `/storage/emulated/0/wg-shield/`, where apps with access to all files can write, and was read back into the shell's arithmetic: an app that changed it during a backup started from the WebUI got a command run as root. The list now stays in the module's own root-only folder
* **Release pipeline: a release no longer merges upstream changes on its own** - the build merged whatever upstream's main held at that moment into the release without anyone reading it first. Now the build stops when upstream has commits main does not hold ("merge and review them in main first"); a release carries only what is on main

### Fork fixes after 2.10-ci21

* **WebUI: the error banner says in words that a tunnel file is no longer valid** - for a tunnel whose file fails the checks when it is loaded, the banner showed the status key itself (*Error - direct connection: invalid_tunnel: Endpoint has no host*). It now says *the tunnel file is invalid:* followed by what is wrong
* **WebUI: an import that skips a file says which and why** - the message after an import said only how many files were skipped and "see Log". It now names the first skipped file and the reason (a bad endpoint, a key that is not a real key, ...) and stays up 8 s; when more were skipped, the Log still lists them all
* **Release pipeline: the release page says what changed** - a release's text held only the build lines (versionCode, sha256, update link). It now also carries the CHANGELOG section written since the last release (*Fork fixes after* that version). A `versionCode` line in that text cannot raise the next release's versionCode: only the build lines above it are read for that

### Fork fixes after 2.10-ci22

* **Import: two files that come out with the same tunnel name no longer replace each other** - names keep only letters, digits, `. _ -` and at most 40 characters, so `a+b.conf` and `a=b.conf` (or `x/BG.conf` and `y/BG.conf` in one zip) both became the tunnel `a_b`: the second file replaced the first one in the same import, and the import still counted two. Now the first one is imported and the other is skipped, with the reason in the message and the Log. A tunnel that existed before the import is still replaced. Restore works the same way
* **Log: a restore writes one line** - the line *restore from ... - N imported, M skipped* also took in the line of every restored file, so it ran over several log lines, and the ones after the first had no date or level. It now carries the two counts only
* **WebUI: the route picture says why a tunnel is down** - its tunnel box said *no handshake* for every down tunnel, also for one that handshakes but carries nothing (the self-healing's *no answer*) or while there is no network. It now says *no answer*, *no handshake* or *no network*
* **WebUI: switching a tunnel on says in words why it is not up** - the message after the switch gave the status token, e.g. *error (endpoint_needs_ipv6)* or *down (no_handshake)*. It now gives the reason as the error banner does (*error (the server address is IPv6 - ...)*), and *down (no handshake)*
* **Release pipeline: a long changelog section no longer stops the release** - the section was cut at 60000 characters, but it goes to the forge escaped (a non-ASCII character takes 6), and Linux refuses one argument over 128 KiB: a section with many such characters failed the release before anything was published. It is now cut where it would take more than 60000 characters escaped

### Fork fixes after 2.10-ci24

* **Private DNS at a private address keeps working on Wi-Fi with the tunnel on** - a Private DNS host name can give a private address (split horizon: the home router's address), and on a phone's hotspot that is itself on the home Wi-Fi that address is not on the phone's own network but is reached through the hotspot. Android validated it before the tunnel came up; once the tunnel captured traffic (also connecting, recovering, or down with the kill switch on) every Private DNS connection to it went into the tunnel, which cannot reach the home LAN, and Private DNS failed until the phone was back on the home Wi-Fi. The new rule 5016 keeps the connections of Android's resolver (uid 1051, AID_DNS: Private DNS of every app, DNS over TLS and DNS over HTTPS, any port) to `10.0.0.0/8`, `172.16.0.0/12` and `192.168.0.0/16` on the Wi-Fi they are bound to - the default network and every other captured network whose interface is a Wi-Fi (`wlan*`). Apps' own connections to those addresses, Private DNS to a public server, and everything on mobile data stay in the tunnel (a carrier's resolver on 10/8 must not get the phone's Private DNS); `100.64.0.0/10` (carrier-grade NAT, the provider's side) is not included. IPv4 only: tunnels often give the phone an IPv6 ULA address and resolver, which must stay in the tunnel. With Private DNS on *Automatic*, a Wi-Fi resolver at a private address beyond the phone's subnet that answers DNS over TLS gets those lookups outside the tunnel too (one on the LAN itself already did). A Private DNS server at a private address inside the tunnel (the VPN server's own resolver) is now sent out on the Wi-Fi as well and is not reached this way. The rule uses only selectors Android's `ip` knows
* **Test harness** - new cases `privdot` and `rule_selectors` (every rule the module makes uses only selectors Android's `ip` knows)

---

## 2.9.4

One phone Back leaves Help.

* **One phone Back leaves Help** - the contents and the links to other sections no longer add steps to the phone's Back, however many sections you opened
* The module's scripts are unchanged

### Fork fixes after 2.9.1-ci6

* **Release pipeline: a release is named after the code it carries** - the fork's `module.prop` on main holds the last release's version (the release writes it there), and a merge of a newer upstream keeps that line, so a build of upstream 2.9.4 would have been published as `2.9.1-ci<run>`. With an upstream merged into main, the release takes upstream's version (from its `module.prop` at the newest upstream commit in the build) and adds `-ci<run>`; the versionCode is counted on from main's as before
* **Release pipeline: an upstream release no longer stops the build** - every upstream version bump edits the `version=` / `versionCode=` lines of `module.prop` and `update.json`, which the fork's release commit writes too, so the build's merge with upstream stopped with a conflict to resolve by hand. A conflict only there now keeps main's side (upstream's other changes to `module.prop` are merged), and the release step checks the merge against the same resolution; any other conflict still stops the build

### Fork changes after 2.9.4-ci7

* **Google Pay works with the tunnel on** - adding money or a card with Google Pay failed at once ("Request Failed") while the tunnel was on: Google's payment server refuses Play services' requests that come from a VPN server. Now only Google Play services' connections to that one server (`payments-pa.googleapis.com`) go out on your Wi-Fi or mobile data directly (rule 5015); every other app, and everything else Play services sends, stays in the tunnel. The server's addresses are looked up by themselves through Android's own resolver - when the tunnel comes up, when the network changes and every minute while the tunnel is up (with the Battery profile only while the screen is on) - and every address seen in the last 24 hours is kept, as Google hands out different ones. On by default; turn it off in Settings (*Google Pay around the tunnel*) or with `ctl.sh set gpay 0`. The status key `gpay=` shows the setting

### Fork fixes after 2.9.4-ci8

* **Google Pay: the address lookup no longer depends on busybox's `timeout`, and cannot hold the module up** - the lookup was bounded with the root manager's busybox `timeout`; a busybox without that applet made every lookup fail, so no address was ever learnt, and without busybox nothing bounded it. A lookup whose DNS answer does not come runs while the watchdog holds its lock, so `ctl.sh` commands and the WebUI waited for it (up to 15 s, or unbounded). Now the lookups of one round share a deadline of 6 s that needs no tool: a lookup still running then is stopped and the round ends (the kept addresses stay); the next round follows a minute later as before
* **Google Pay: Play services installed after the first look is found** - the package manager was asked once for Play services' uid, and "not installed" stayed until the next reboot, so Play services installed later got no rule 5015. Now "not installed" is asked again every 10 minutes
* **Release pipeline: no guessed merge of `module.prop` after criss-cross merges** - when main and upstream had merged each other, they have more than one merge base; keeping main's version lines in a `module.prop` conflict then merged the file against whichever base git named first, which depends on commit times, and an upstream change to another line of the file could be lost without a word. Such a conflict now stops the build with the reason in the log (resolve by hand, as for any other conflict)
* **Release pipeline: a runner git older than 2.38 is named as the cause** - the merge check needs `git merge-tree --write-tree` (git 2.38); an older git refused it, and the build reported a merge conflict to resolve by hand, the release step "merge tree differs" (also for an upstream merge without any conflict). The log now says that git 2.38 or newer is needed
* **Speed test: a server's result counts for all its tunnels** - testing a box that holds only some of the tunnels on one server address (Favorites, for example) dropped the other tunnels of that address from the saved results, so the auto-switch ranked them as never tested. The new result now names them too
* **Speed test: two tests started at the same moment no longer run together** - a second test (the WebUI and `ctl.sh test` at once) that came in the instant after the first one had taken the test lock, before it had written its process id there, took the lock over, and both used the test interface and rules. Such a lock now counts as busy; one left like that for 30 s is taken over as before
* **Help and README: what Google Pay around the tunnel sends outside the tunnel** - the texts said only Play services' connections to "that one server" go around the tunnel and that only Android's network check and the login page ever go out on the network itself. The rule works by address, so Play services' connections to another Google service on one of those addresses go the same way; it stays while the kill switch blocks; on an IPv6 tunnel over a network without IPv6, Play services' IPv6 to those addresses is refused so it takes IPv4; and the lookup pings once a minute also with *Check every: Off*. Help (rule 5015, the setting, its command, the files list), the WebUI row and the README now say so

### Fork fixes after 2.9.4-ci9

* **No rule of a killed host-name lookup stays behind** - while a host-name server is looked up, rule 5001 sends root's DNS query (port 53) to that resolver around the tunnel for a moment. A lookup whose processes were all killed midway (a speed test stopped hard, for example) left the rule in place for as long as the tunnel stayed on, and the rules check warned about it. The next check now removes it
* **Google Pay: the 24-hour window also holds while no lookup runs** - every address of Google's payment server seen in the last 24 hours keeps its rule 5015, and older ones were meant to lose it. That was checked only when the addresses were looked up, which happens only while the tunnel is up and, with the Battery profile, the screen is on: while the tunnel was down (kill switch) or the screen stayed off, an address not seen for days still went around the tunnel. The window now applies whenever the rules are set
* **Restart during a Google Pay lookup leaves nothing running** - *Restart WG Shield* stops the watchdog with a signal; arriving during a Google Pay address lookup, it left that lookup's ping running and its temp file in `state/` until the next boot, and the lock for the next command to take over. The watchdog now stops the ping, removes its own temp files (also a copy of a tunnel's settings with its private key, when it was just loading one) and releases the lock before it ends
* **A host-name lookup round stays within 18 seconds** - a host-name server is looked up under the watchdog's lock, which every command waits up to 20 s for, with up to 6 s per resolver. With DNSCrypt Proxy older than 2.1.20-r4 there are five resolvers (Quad9 first), so a round whose resolvers did not answer held the lock for 30 s, and a command given meanwhile (switching the tunnel off, for example) answered *busy - try again*. The 18 s of a round are now shared out: 6 s each for three resolvers, 3 s each for five
* **One round of host-name lookups per check** - a host-name tunnel found down is looked up again, and the first recovery step in the same check rebuilds it, which looked the name up once more: when no resolver answered, the watchdog held its lock for two rounds (up to 36 s) and commands answered *busy - try again*. A lookup that failed is not repeated in the same check now; the next check asks again
* **Switching on a host-name tunnel waits one round of lookups, not six** - `ctl.sh up` (the WebUI switch, the Action button), *Resume* and *Restart* wait up to 6 checks for the first handshake. A host-name tunnel whose lookups got no answer made every check slow (a round of lookups each), so the command could take about two minutes while the WebUI waits 30 s and then said the module gave no answer. The wait now also ends once 6 seconds have passed, so such a command runs one round of lookups
* **"Busy - try again" no longer after the change was made** - *Pause* and *Resume* changed the pause first and then waited for the watchdog's lock: when it stayed busy they answered *busy - try again* although the pause had started or ended. They now wait for the lock first, so *busy* means nothing changed. When the lock stays busy after a switch or a resume is saved, the answer now says the change is saved and the watchdog applies it at its next check
* **The log says why a host name cannot be looked up** - host-name servers are looked up with the root manager's busybox (`nslookup`, `timeout`). Without it, or with a busybox that lacks one of the two, such a tunnel stayed at *Looking up ...* and nothing in the log said why. One warning now names the reason
* **WebUI: a speed test of a big box is not reported as failed** - the page waited 5 minutes for a test; a box of more than about 19 server addresses (or host-name servers that wait for the watchdog) takes longer, and the page said the module gave no answer while the test went on and saved its results. The page now waits as long as the box can take (about a minute per tunnel, at least 5 minutes)
* **Release pipeline: the release name does not depend on commit times** - the release takes its version from upstream's `module.prop` at the merge base of upstream's tip and the built commit. Upstream's tip is fetched again at the release step: when upstream moved in between and merged a commit of the fork (as a merged pull request does), there were two merge bases, git named one by commit time, and the release could be named after the fork's own last release line. With a merge built in the run the version is now read at that merge's upstream parent; without one, several merge bases stop the release (dispatch again)
* **A restart that finds the module busy leaves the watchdog running** - *Restart WG Shield* stops the watchdog first, then waits for the lock to rebuild the tunnel. When the lock stayed busy it answered *busy - try again* and started no new watchdog: nothing looked after the tunnel (no network changes, no kill switch repair, no recovery) until the next restart or reboot. The watchdog is now started again in that case too, and the answer says the tunnel was not rebuilt
* **Speed test: a tunnel imported again on another server is not ranked by the old server** - its result stayed under the old server address, so the Tunnels tab grouped it there and Auto-switch ranked it by a server it no longer uses (a failed test put it last). Importing a tunnel with another server address now drops its name from the old result; imported again on the same server (a restore, for example) it keeps the result
* README and Help: *Check every: Off* - the README said Off sends no pings at all, and Help that Battery / Always has no effect then; Google Pay's address lookup still pings once a minute and follows the profile
* README and Help: the rule table lists rule 5001 - root's DNS query to the resolver while a host-name server is looked up, for a few seconds

---

## 2.9.3

Help reads better on the phone.

* **Help reads better on the phone** - table rows are stacked (the name on top, its text under it at full width, no more sideways scrolling), every example command sits in a box with its own **COPY** button (only that one command is copied, never its comment), and an arrow at the bottom right jumps back to the top
* **Help ‹ BACK returns to the dashboard** also after a jump through the contents (it went back only to the top of Help)
* The module's scripts and the WebUI are unchanged

---

## 2.9.2

Fixes after 2.9.1 - most of them by [ivangotoy](https://github.com/ivangotoy) (PR #4): security, IPv6, file handling and WebUI messages.

* **WebUI: a star shows at once** - a star tapped while the 4-second status read was still running showed only at the next one; the list now refreshes right after the change
* **WebUI: no "invalid file" row while a tunnel is deleted** - a status read that ran during *Delete* could list the tunnel for a moment as "invalid file - import it again"; a tunnel whose file is gone is left out
* **WebUI: the Backup card follows a backup made in the terminal** - `ctl.sh backup` / `delbackup` showed in the Tunnels tab only after opening it again; the card now reloads when the backup zip changes

---

## Fork fixes after 2.9.1-ci5

* **DNS Test and Leak Test say when the browser does not open** - the buttons hand the site to the phone's browser (`am start`); when that failed (no root bridge, the command refused, *Activity not started*) nothing happened and nothing was shown. A message says so now
* **A WebUI action whose command does not run says so** - when the root manager's bridge threw or gave no answer in time, an action (switch, import, backup, a setting...) ended without any message; a toast says the module gave no answer now. The 4-second status poll keeps its banner
* **The Tunnels tab's backup and Download lists say when they cannot be read** - when the module gave no answer they kept showing *Looking for a backup...* / *Looking for exports...*; they show their error line now
* **Dashboard *Check* no longer stays at *Asking...*** when the module gives no answer; it shows the error like a failed IP service
* **Settings kept when the first boot after an update from 1.0-r3 or older cannot move them** - the move of `/data/adb/wg-shield.conf` into `/data/adb/wg-shield/` deleted the settings already in the new place first and, when the rename then failed, the old file too: every setting was back at its default. A failed rename now keeps both, and the next boot tries again
* **The log says when those settings could not be moved** - a warning names the old file, kept for the next boot, instead of "nothing newer"
* README: *How it works* and the networking set no longer say WG Shield uses no iptables rules at all - the DNS redirect has its own chains (`wgs_dns`, `wgs_dnss`, `wgs_dnsb`)
* **Release pipeline: no build-result read or written through a link** - after the unprivileged build user ran, the build step read `.ci-out/upstream-desc` and wrote `.ci-out/desc` as root through any link the build had put there (or in place of `.ci-out`, which a merged upstream tree can also do), and the release step read the results through a linked `.ci-out`. A `.ci-out` that is a link is refused now, a linked `upstream-desc` is not read, and `desc` is removed before it is written. `merge.bundle` and `src` are removed before root writes them too: a merged upstream tree that tracks them as links sent root's writes into the link targets
* **Test harness** - new cases `zip_links` (symlink entries in an export zip or the backup) and `migrate_fail`; `ci_release` also fails a run after the publish, loses a create POST that was never applied, and plants links in the build results; `no_remote_assets` scans every WebUI file for any load from another host; the WebUI checks (`webui`, `tests/webui_rows.js`) read every page and drive the page's failure messages with a fake root bridge, which hands back am's stderr only when `am start` carries `2>&1`

## Fork fixes after 2.9.1-ci2

* **The module zip carries `THIRD_PARTY_NOTICES.md`** - the zip built by the release pipeline holds `system/bin/wg` and `system/bin/awg` (wireguard-tools, amneziawg-tools, GPL-2.0) but only the module's own `LICENSE` (MIT); the notices file that names their license and source is packed next to it now
* **An Address or DNS entry with `?`, `*` or `[` in a tunnel file** was matched against the files of the folder the command ran in: `Address = 10.2.0.?/32` was imported as `10.2.0.7/32` when a folder `10.2.0.7` held a file `32`, and `DNS = 10.2.0.?` became the servers `10.2.0.7` and `10.2.0.9` when such files were there. Such entries are now checked as written (the Address refused, the DNS entry skipped)
* **A file write that cannot finish leaves no temp file** - settings, favorites, the status file (and its copy at the old place), the description line in `module.prop`, the speed test results and the watchdog's own files are written as `<file>.tmp.<pid>` and renamed; when the write or the rename failed, that temp file stayed until the next boot. It is removed at once now (a failed setting or star is still reported as not saved)
* **A last line without a line break** in `settings.conf` or `favorites` (edited by hand) or in a backup's `favorites.txt` was not read: a `KILLSWITCH=0` there left the kill switch on, the last favorite lost its star, and *Restore* gave it none. It counts now
* **Release pipeline: a draft whose create reply was lost is removed** - when the forge created the draft release but its answer never arrived, the failed run left that draft behind (it had no id to delete). The cleanup now looks it up in the forge's draft list and deletes it only when exactly one draft has exactly that tag; otherwise it is left and the run fails as before
* **DNS failover: a switch that could not be saved is not reported as done** - when the next DNS server of the line could not be written to the state folder, the log still said "switching to" it and the DNS chain was rebuilt for the old server. The log now says the switch could not be saved, and nothing is rebuilt; the next check tries again
* **Speed test: results that could not be saved are logged** - the run still prints its results, and the log now says they were not kept
* **A rule batch whose rename failed is removed at once** - `rules.batch.<pid>.new` stayed in `state/` until the next boot
* **DNS Test and Leak Test open in the browser** - the root manager loaded these links inside the WebUI's own WebView, where the outside site's scripts could reach the root bridge (`ksu.exec`). They now open in the phone's browser
* **The WebUI loads nothing from another host** - the main page and the help page loaded the Share Tech Mono font from fonts.googleapis.com on every open, a request to Google from the root manager's WebView. Both pages now use the local monospace font (the font list already falls back to it)
* **Test harness** - new cases `parse_glob`, `write_fail`, `write_fail_tick`, `last_line`, `ci_release` and `no_remote_assets`: the release pipeline (`.forgejo/module-ci.sh`) runs offline against a fake forge (stub `curl`, a local git repo, a made-up token) - a draft whose upload failed is deleted, a release whose publish reply was lost is kept, a whole run commits `update.json` and `module.prop`, the token never appears in `curl`'s arguments, and the build step packs the module's files

## 2.9.1-fork3

2.9.1-fork2, plus:

* **Updates** - `update.json` and `module.prop` name 2.9.1-fork3 (versionCode 18); `zipUrl` points at the Forgejo release `v2.9.1-fork3`, asset `wg-shield-arm64-v2.9.1-fork3.zip`
* **A tunnel imported from an export file ending in `.CONF`** (any letter case) kept the ending in its name (`GAMMA.CONF` instead of `GAMMA`); the ending is cut in any case now, as for `.conf`. A tunnel imported that way by 2.9.1-fork2 keeps its old name; importing the file again adds it under the short name, and the old one is removed by hand

## 2.9.1-fork2

2.9.1-fork1, plus:

* **Updates** - `update.json` and `module.prop` name 2.9.1-fork2 (versionCode 17); `zipUrl` points at the Forgejo release `v2.9.1-fork2`, asset `wg-shield-arm64-v2.9.1-fork2.zip`
* **A backup with a tunnel file placed by hand under a name a zip cannot hold** (`my vpn.conf`, `a*b.conf`) - *Backup* failed as a whole ("storage full?") and wrote nothing: the name was split into words on the way into the zip. Such files are now left out of the backup with a line in the log; the other tunnels are saved, a name over 40 characters as before
* **A file in Download with a line break in its name** - `ctl.sh files` printed the name as it is, so its second part became a line of its own in the output; a name ending in `ok=0.zip` made the WebUI's file list show "Could not read Download". Such a file is no longer listed (it could not be imported or deleted from the list anyway)
* **An export zip whose files end in `.CONF`** (any letter case) - the WebUI's file list counted them as configs and offered *Import*, which then found "no .conf files"; they are imported now
* **An import that cannot write the tunnel file** (storage full) left its half-written copy, private key included, in `tunnels/` until the next boot; it is removed at once now
* **An export zip or backup with a line break in an entry's name could make root read a file outside it** - the root manager's busybox `unzip` keeps the line break, and the list of unpacked files was read one line at a time, so an entry named `a`, line break, `/some/folder/x.conf` was imported from `/some/folder/x.conf` (any app can put a zip in Download or replace the backup in shared storage). Such entries are skipped now, by *Import* and by *Restore*
* Help, *Files*: `settings.conf` also holds LAN DNS through the tunnel and kill switch on error
* **`build.sh` no longer builds an unchecked source folder** - a source folder that already existed was used as it was, also one left by a `build.sh` older than the checks or placed by hand. A checked folder now keeps a `.wgs-checked` file with the pins it was checked against; a folder without it, or with other pins, stops the build until it is moved away
* **Test harness** - new cases `backup_names`, `files_newline`, `import_case`, `resolve_backslash`, `import_write_fail`, `zip_newline`; `dns_killed` also kills the first IPv6 DNS refusal chain after its jump; `build_fetch` checks the `.wgs-checked` mark

---
## 2.9.1-fork1

Upstream 2.9.1, plus:

* **Updates from the fork, not from upstream** - `module.prop`'s `updateJson` points at this fork's `update.json` (Forgejo `git.digtvbg.com/ivangotoy/wg-shield-arm64`), and its `zipUrl` points at the fork's Forgejo release `v2.9.1-fork1`, asset `wg-shield-arm64-v2.9.1-fork1.zip`, instead of upstream's: the root manager does not offer upstream's release over this fork. `update.json` keeps `version` and `versionCode` equal to `module.prop`
* **`up` waits for the first handshake again** - `ctl.sh up`, the Action button, resume and restart are meant to tick for up to 6 seconds while the tunnel connects; a shared counter ended that wait after the first second, so they answered "connecting" although the handshake came a moment later
* **Tunnel names that start with a dash** (`-home`, allowed by the WireGuard app too) - the favorite star could not be set or cleared, a backup held no tunnel at all although it reported them as saved, and names like `-n` were missing from the list
* **IPv6 through the tunnel with a tunnel address in a long form** - `Address = 10.2.0.2/32, FD00:0:0:0::2/128` was added to `wgs0` but never recognised (the system lists it as `fd00::2`), so IPv6 stayed blocked instead of going through the tunnel
* **File names in Download with a backslash** - the WebUI's file list, delete and import messages split such a name into two lines (mksh's `echo`); printed with `printf` now
* **A tunnel in error is torn down once** - while a tunnel could not be built (kill switch on error off) every watchdog tick and every WebUI poll ran the whole teardown again, about 25 `ip` / `iptables` calls; now only when something of the tunnel is still there
* **Files keep their usual modes after a tunnel was loaded or imported** - writing a tunnel file set the whole process to create private files from then on (`umask 077`): the watchdog rewrote `module.prop` (the description line) as `0600` after the first tunnel load. The private mode is now set only for the tunnel files themselves, which stay `0600`
* **A file in Download with `|` in its name** is listed, imported and deleted under its whole name (the WebUI cut it at the `|`, so Import and delete did not find it). `ctl.sh files` now prints `file=size|mtime|configs|name`, the name last
* **Deleting a tunnel waits for a running speed test** - `ctl.sh remove` now refuses while a speed test runs, as *Delete all* already did (the test could be loading that tunnel's file)
* **A star set during a restore is kept** - `ctl.sh fav` now writes the favorites under the watchdog lock, like restore, which rewrites them too
* **`build.sh` checks the sources it downloads** - the wireguard-tools and amneziawg-tools tarballs against pinned SHA-256 values, the git fallback against pinned commits; a tarball that does not match is not used and the git fallback is taken, a commit mismatch stops the build
* **Boot clears what an interrupted command left in `state/`** - temp files, rule batches and the backup / restore folders of a process killed in the middle
* **Boot also clears the temp files of interrupted writes outside `state/`** - settings, favorites, speed test results, `module.prop` and imported tunnels (whose copy holds the private key); tunnel names with dots are kept
* **The exit address is asked over HTTPS only** - `exitip` (Dashboard **Check**) fell back to plain HTTP (`ip-api.com`, then `ipinfo.io`) when both HTTPS services failed or the phone had no `curl`; that answer could be read and changed on the way. A third HTTPS service, `ifconfig.co`, takes its place; without `curl`, or when all three fail, Check shows an error. `proto=` stays, always `https`
* **No more world-writable files** - the root manager starts the module's scripts with umask `0000` (seen on KernelSU), so `module.prop`, every file in `state/` and the log were `666`. Every script now sets umask `022`; the first boot after the update removes group / other write from `module.prop`, `state/` and `logs/` (the `600` files - tunnels, settings, favorites, speed test - stay `600`)
* **A long imported file name that starts with a dot** - the name was cut to 40 characters before `tunnel_` was put in front, so the tunnel was imported and listed under a 47-character name that `up`, `remove` and the favorite star refused ("no such tunnel"); now cut after the prefix
* **Address prefix and MTU with leading zeros** - `ip` reads `/08`, `/010` and `MTU = 01400` as octal: the tunnel came up without its address (`/08` refused), with another prefix (`/010` = `/8`) or with MTU 768 (no IPv6 on `wgs0`). The numbers are now taken as decimal, and a zero-padded prefix like `/024` is accepted
* **LAN Cloak's `updated=` with a leading zero** - read as octal, and `08` / `09` made `ctl.sh poll` end with an arithmetic error at the `lancloak_age` row under bash and busybox ash. It is read as decimal now
* **An IPv6 Address that `ip` refuses** - a prefix over 128 or not a number (`/129`, `/ff`), a second `/`, or a malformed address passed the import: the tunnel was listed with IPv6, and `ip -6 addr add` refused the address when it came up. It is now ignored with the note `bad-IPv6-address-ignored`, like other bad IPv6 addresses
* **`ctl.sh pause` with leading zeros** - run with bash or busybox ash, `pause 010` paused for 8 minutes (octal) and `pause 08` stopped with an arithmetic error and no answer; the minutes are now read as decimal in every shell
* **Other modules' values and hand-placed tunnel files in the WebUI's data** - `ctl.sh poll` printed the LAN Cloak, DNSCrypt Proxy and VPN Hotspot values and the tunnel rows, and `list` its rows, with `echo`: a backslash in them (mksh's `echo`) started a line of its own that the WebUI read as one of WG Shield's keys. Printed with `printf` now (a tunnel file with a backslash in its name is no longer listed at all, see below). The backup's date (`backup-info.txt` in shared storage, where apps can change it) is used only when it is a number, else the zip's time
* **No DNS to the router while the DNS redirect is rebuilt** - with LAN DNS through the tunnel on, a change of networks (or a new server) deleted the redirect chain and built it again: for the 10-20 `iptables` calls in between, a lookup sent to the Wi-Fi's resolver went to the router (and DNS into the tunnel to the network's resolver). The new rules now go in first under other names (`wgs_dns_n`, `wgs_dnss_n`), which take the DNS until the chains are back, and are removed then
* **A DNS redirect rebuild that was killed midway** - the bookkeeping file of the redirect (`state/dns.want`, `dns6.want`) was removed when the rebuild started and written again only at its end: killed in between (the WebUI closed hard, the watchdog stopped), the chains were left without it, and turning the tunnel off, an error or uninstalling removed the IPv6 ones no more, an error with *Kill switch on error* the IPv4 ones neither (nat `wgs_dns` stayed until the next reboot). The file now stays for the whole rebuild
* **An IPv6 Address of `::`, `::1` or a multicast address** (`ff02::5`) passed the import like a usable one; `ip -6 addr add` refuses these on an interface, so the tunnel was listed with IPv6 and came up without it. Now ignored with the note `bad-IPv6-address-ignored`
* **An IPv6 DNS server that is not an address** - the DNS line's IPv6 entries were checked for their characters only: the first one that passed (`fd00::1::2`, nine groups, a group of five digits) was taken as the tunnel's IPv6 DNS, `ip6tables` refused it, and a valid IPv6 server later in the line was never used. Such an entry is now skipped
* `ctl.sh diag` showed an empty backup date when `backup-info.txt` has no number; it shows the zip's time now, as *Backup* does
* **The Action button's message** and the host-name lookup's answer went through `echo`: run with mksh (`/system/bin/sh`), a backslash in an error that quotes a tunnel file split the message into two lines and cut it. Printed with `printf` now
* **`build.sh` never builds an unchecked source tree** - the git fallback cloned into the source folder before the commit was checked, and a run that stopped there (the `git checkout` failed, or the run was killed) left the folder: the next run took it as it was and built it. The source now goes to `<folder>.part` and is renamed only once it is checked
* **Tunnel files placed by hand under a name import refuses** (spaces, `*`, a backslash, over 40 characters) were listed as tunnels that up, remove and star then refused, and a name with a space was split into several rows; such files are no longer listed, also not from the WebUI's cached rows of an earlier version (they stay in the folder; Clear all and Backup still take every `.conf`)
* **No IPv6 around the kill switch when a tunnel goes into error** - with *Kill switch on error*, a tunnel that carried IPv6 and could no longer be built (its file gone or invalid) had its IPv6 table emptied before the IPv6 rules into it were made unreachable: for the `ip` calls in between, IPv6 (unbound, and bound to the Wi-Fi) left directly through the network. The table's unreachable route now stays until the tunnel is torn down
* **LAN DNS through the tunnel on a Wi-Fi with IPv6** - lookups sent to the router's IPv6 address (its ULA or link-local address) were left alone: the router still saw them while the setting was on, with the kill switch on or off, and with a tunnel that carries IPv6 too. IPv6 DNS that would leave through a network whose DNS goes to the tunnel is now refused (ip6tables filter chain `wgs_dnsb`, first in `OUTPUT`), so the phone asks the IPv4 resolver, which is redirected; carrier services and a network Android is still checking keep theirs. A changed layout puts the new chain in before the old one goes, also after a rebuild that was killed midway. A Wi-Fi with only IPv6 resolvers has no name lookups while the setting is on
* `ctl.sh` usage, Help: `exitip` asks over HTTPS only (the usage still named a plain HTTP fallback); auto-switch tries the same country first, then the other tunnels; an IPv6 endpoint is no reason for import to skip a file
* README: the status file keys `pause_left`, `rx`, `tx`, `nets`
* README, *Verify*: the command that blocks the server works for an IPv6 server too (`[2001:db8::1]:51820` was cut at the first colon); the undo removes the rule it added
* **Test harness** - the host-name endpoint lookup (new case `resolve`); the IPv6 DNS case without ip6tables failed on a PC since 2.7 (the test left `ip6tables-save` working); `-k dns6` alone runs; `status_backslash` expects the 2.9 Endpoint error text; new cases `wait_up`, `dash_name`, `v6_address`, `outside_names`, `import_long_dotname`, `leading_zero`, `pause_zero`, `poll_sibling_text`, `v6_prefix`, `dns_killed`, `dns6_bad`, `build_fetch`, `hand_names`, `ks_error6`, `landns6`; `dns_route`, `landns` and `dns6` check the rebuild

---
## 2.9.1

IPv6 endpoints tested on a real IPv6 network - no longer experimental.

* **IPv6 endpoints are no longer experimental** - tested on mobile data with IPv6 (Vivacom, Bulgaria): handshake over IPv6 in a few seconds, IPv4 and IPv6 through the tunnel, the speed test measures the IPv6 server, hotspot devices go through it. Switching to a Wi-Fi without IPv6 shows the error within seconds (direct, or no internet with *Kill switch on error*), switching back brings the tunnel up by itself within seconds, and after a reboot it comes up over IPv6 on its own
* Help, README: the "experimental" notes removed

---
## 2.9

A closed gap in the host-name lookup, the exit address over HTTPS, IPv6 endpoints and three new options - written by [ivangotoy](https://github.com/ivangotoy) (pull request #3). Thank you!

* **The host-name endpoint lookup opens the way around the tunnel only for itself** - while a name was looked up (up to 6 s per resolver, again at most once a minute while the tunnel does not answer), rule 5001 sent every packet of the phone to the resolver's address around the tunnel. Since 2.8 these are 1.1.1.1, 1.0.0.1 and 8.8.8.8, which apps and Android's Private DNS use as well (DoT / DoH): such a connection left the tunnel for that moment, with the kill switch on too. Now the rule takes only root's DNS query (`uidrange 0-0 dport 53`); with an `ip` that does not know `dport` in rules, root's packets only; without `uidrange` as before
* **An IPv6 DNS server written in a long form is used** - `DNS = FD00:0:0:0::53` (capitals, zeros not shortened) was set up, then not recognised in the rule list (ip6tables prints `fd00::53`), removed again, and IPv6 DNS was left to the network with a warning. The rules are now compared as ip6tables prints them
* **Addresses with leading zeros are refused** at import (`Endpoint = 010.1.1.1:51820`, `Address = 10.2.0.02/32`, the same in `DNS =`): one tool reads `010` as 10, another as 8 (octal), and iptables refuses it
* **LAN DNS through the tunnel** (Settings, off by default; `ctl.sh set landns 0|1`) - a resolver on your Wi-Fi (the router) stays local, so the router sees every name the phone looks up. With the setting on, and only while the tunnel is up, plain DNS (port 53, IPv4) that leaves through the Wi-Fi or another network that goes through the tunnel is sent to the tunnel's DNS too; nat `POSTROUTING` chain `wgs_dnss` gives those queries the tunnel's own source address. Names only the router knows (`printer.lan`) stop resolving meanwhile. While the tunnel is connecting or down - also with the kill switch on - the router is asked again and sees the lookups: Android's network check and a login page need the network's resolver, and their lookups cannot be told apart from an app's. Carrier services, a network Android is still checking, the lookup of a host-name endpoint and a resolver reached over IPv6 are left alone; nothing is done while DNSCrypt Proxy takes DNS. The chain is rebuilt when the networks change, checked as the kernel lists it, repaired when someone else changes it. Dashboard *DNS* row: `+ LAN`; status keys `landns=` and `dns_lan=`
* **Several DNS servers: the next one takes over** - of `DNS = 10.2.0.1, 10.2.0.2` only the first IPv4 server was ever used; when it stopped answering, every lookup failed although the tunnel was up. Now all IPv4 servers of the line are kept. When the tunnel check found the tunnel answering, and at most once a minute, the server in use is asked one question through the tunnel (`example.com`, busybox `nslookup`, 3 s); any DNS answer counts, also "no such name". No reply twice in a row: the redirect goes to the next server of the line (a warning in the log, `dns_server=` shows the one in use), after the last one to the first again. A tunnel that is loaded again starts with the first server. With several servers the chain starts with a `RETURN` for each of them, so the question reaches the server it is meant for. No checks (screen off in the Battery profile, checks off) = no question. Of the IPv6 servers only the first is used
* **The exit address is asked over HTTPS** - `exitip` (Dashboard **Check**) asked `ip-api.com` over plain HTTP: anyone between the VPN server and that service could read and change the answer. Now Android's `curl` asks over HTTPS, certificate checked - `ipinfo.io/json` (address, city, country, `org`), then `ipwho.is` (address, city, country, `isp`). Only without `curl`, or when both fail, the old plain-HTTP requests are used. The output keeps its keys and adds `proto=https|http`; the WebUI says when it was plain HTTP
* **Kill switch on error** (Settings, off by default; `ctl.sh set ks_error 0|1`) - a tunnel that cannot be built (its file missing or no longer valid, `setconf` refused, the tool or the kernel support missing) removes everything and the phone goes direct, kill switch or not. With the setting on and the kill switch on, traffic stays blocked then the way a down tunnel blocks it: the unreachable route in table 51820 with the capture rules 5020-5022, IPv6 unreachable, the local rules kept (LAN, hotspot, Android's network check, login page), no `wgs0`, no endpoint rule, no DNS redirect. From the first tick after boot too. Log: `state: error (...) - kill switch blocks traffic`; the module description and the WebUI banner say the same. It ends when the tunnel can be built, another tunnel is switched on, or the tunnel is turned off; a pause, a VPN app and turning the tunnel off never block. Status key `ks_error=`
* **IPv6 endpoints** - `Endpoint = [2001:db8::1]:51820` was refused at import. A literal IPv6 address in brackets is accepted now (hex groups and `::`; no zone, no IPv4-mapped form). Rule 5000 for it is an IPv6 rule (`to <address>/128`, into the default network's table), set before the first handshake like the IPv4 one and removed with the old endpoint, also when the next tunnel's endpoint is of the other kind. It sits before the IPv6 rules 5020-5022, so the tunnel's own packets get out and nothing else does. The address is kept in the form the system lists it in (`ip -6 rule` shows `2001:0DB8:0:0:0:0:0:1` as `2001:db8::1`), so the rule is recognised and two spellings of one server are one address for the speed test and the auto-switch. The network needs IPv6: on a network without an IPv6 default route, or with IPv6 off for the phone, the state is error (`endpoint_needs_ipv6`), checked at every tick, so the tunnel comes up by itself on a network with IPv6. The speed test measures such servers too. Host names are still looked up as IPv4 addresses. Status `endpoint=[address]:port`.
* **A backslash in outside text no longer adds lines in the WebUI** - the WebUI runs commands in `mksh`, whose `echo` reads backslashes. The IP service's answer (`exitip`) and an error that quotes a tunnel file (`Endpoint = bad\nimported=7:1` in a crafted export) could add lines to a command's result, to the log and, for a tunnel file edited after import, to `module.prop`. These texts are now printed with `printf`, as the status file is since 2.7
* **The error banner says first what it means for you** - "Error - direct connection: ..." or "Error - no internet (kill switch): ...", then the reason, so the important part is not cut off on a phone screen
* Help, README: the new settings, IPv6 endpoints, several DNS servers, the exit address over HTTPS

Tested on Poco F6 Pro, Xiaomi.eu ROM (HyperOS 3, Android 16), kernel [GKI_Kernel_SukiSU](https://github.com/nikakvo/GKI_Kernel_SukiSU), with DNSCrypt Proxy 2.1.20-r4: install over 2.8 with tunnels and settings kept, the host-name lookup, the exit address over HTTPS, kill switch on error (also across a reboot), LAN DNS through the tunnel with Wi-Fi off / on, DNS failover, IPv6 endpoints on networks without IPv6, hotspot, reboot

---
## 2.8

No more Quad9.

* **Host-name endpoints are looked up at Cloudflare, then Google** (`1.1.1.1`, `1.0.0.1`, `8.8.8.8`) instead of Quad9 - Quad9 stops answering in some countries (France from 24 November 2026). These are the addresses DNSCrypt Proxy 2.1.20-r4 lets root query directly; with an older DNSCrypt Proxy installed, Quad9 is still asked first so such a tunnel keeps starting
* **The self-healing ping goes to 1.1.1.1, then 8.8.8.8** (was 9.9.9.9) - still only through the tunnel
* Help: self-healing, host-name endpoints

Tested on Poco F6 Pro, Xiaomi.eu ROM (HyperOS 3, Android 16), kernel [GKI_Kernel_SukiSU](https://github.com/nikakvo/GKI_Kernel_SukiSU), with DNSCrypt Proxy 2.1.20-r4: a tunnel with a host-name server, a blocked server noticed by the ping and fixed by a restart, Proton and AmneziaWG tunnels, hotspot laptop through the tunnel, reboot.

---
## 2.7

Name lookups on mobile data without DNSCrypt Proxy, a faster first handshake, and a set of fixes - most of them found and written by [ivangotoy](https://github.com/ivangotoy) (pull request #1). Thank you!

* **Name lookups work on mobile data without DNSCrypt Proxy** - Android asks the resolvers of the network it is on. On mobile data the tunnel carried those queries to the carrier's resolvers, which do not answer queries coming from the VPN server: every lookup timed out while the tunnel itself was up. Now app DNS (port 53) that goes into the tunnel is sent to the first IPv4 server of the config's `DNS =` line (nat chain `wgs_dns`, `-o wgs0` only), and IPv6 DNS to its first IPv6 server while the tunnel carries IPv6. Only DNS that already goes into the tunnel is touched: a resolver on your Wi-Fi (the router) stays local as before, and carrier services (VoLTE / IMS, MMS), Android's network check and the captive portal login keep their network's DNS. A config without `DNS =` leaves DNS to the network. While DNSCrypt Proxy takes the phone's DNS (its redirect to 127.0.0.1), WG Shield does nothing with DNS; while DNSCrypt Proxy is paused, the tunnel's DNS answers. The rules are read with `iptables-save`, so WG Shield never holds the iptables lock that VPN apps and other modules need. Removed when the tunnel is off, paused, an app VPN is on, or the tunnel failed with the kill switch off; repaired if someone else changes it
* **Dashboard → Tunnel → DNS** shows who answers DNS: the tunnel's DNS (with its address), DNSCrypt Proxy, or the network's. Status keys `dns=` and `dns_server=`; the Report lists the DNS rules
* **The first handshake of a new server is not lost** - on a switch to another tunnel, a recovery step on another server, and when a host-name endpoint moves, the rule that sends the tunnel's own packets around the tunnel (5000) now knows the new server before WireGuard contacts it. Before, the first handshake could go into the tunnel itself and WireGuard tried again only after about 5 s
* **Settings changes no longer race the watchdog** - `up`, `switch`, `down`, `remove`, `removeall` and every `set` change `settings.conf` under the watchdog lock. Before, a change made while the watchdog was busy could be overwritten by it (the auto-switch saves the tunnel it switched to), so a `down` or `set killswitch` could be undone silently
* **Taking over the lock of a crashed process is safe** - two processes that both noticed a dead lock holder could both end up holding the lock; now only one wins
* **Tunnel files are checked more strictly** - the endpoint port must be 1-65535, and an IPv4 endpoint and the `Address` must be real addresses. Before, for example `Endpoint = 999.1.1.1:99999` was imported and failed only when the tunnel started
* **Zip entries with spaces in their name are imported** - a `.conf` such as `my vpn.conf` inside an export zip or the backup was skipped; now it is imported (as `my_vpn`)
* **Busybox of APatch and Magisk is found too**, not only KernelSU's - needed for host-name endpoints, `exitip` and `restart`
* **The status file keeps backslashes** in values (written with `printf`, not `echo`)
* **WebUI** - the star, ✕ and switch of a tunnel row and the country boxes read the tunnel name from the page data instead of inline code, so no name can break them
* **`wg` updated to wireguard-tools v1.0.20260223** (was v1.0.20250521); the commands WG Shield uses did not change. `awg` unchanged
* **Help** - section 6 (Import: the `DNS` line) and section 8 (DNSCrypt Proxy) describe the tunnel's DNS

Tested on Poco F6 Pro, Xiaomi.eu ROM (HyperOS 3, Android 16), kernel [GKI_Kernel_SukiSU](https://github.com/nikakvo/GKI_Kernel_SukiSU), Proton VPN WireGuard tunnels: switching servers (handshake at once), DNSCrypt Proxy paused on mobile data (tunnel's DNS answers, sites load) and on Wi-Fi (Wi-Fi validated after off / on), DNSCrypt Proxy resumed (DNS rules removed), WebUI tunnel controls, hotspot laptop through the tunnel, calls / SMS / VoLTE, reboot.

---

## 2.6

Backup and restore of your tunnels.

* **Backup** (Tunnels tab, new section) - saves every tunnel and your stars to `/storage/emulated/0/wg-shield/wg-shield-backup.zip` - the same kind of zip the WireGuard app exports (one `.conf` per tunnel, plus `favorites.txt` and `backup-info.txt`), so the WireGuard / AmneziaWG app can import it too. One backup: a new one replaces it (tap twice when one exists); the new zip is unpacked again and compared file by file before it takes the old one's place, so a failed backup never destroys the previous one. The section shows how many tunnels the backup has, when it was saved and its size
* **Restore** (tap twice) - imports the tunnels of the backup and gives the backed-up favorites their star again; a tunnel with the same name is replaced, the others stay, the tunnel that is on is not changed
* **The backup survives** removing or reinstalling the module and **Clear all**; **✕** (tap twice) deletes it
* Command line: `backup`, `restore`, `backupinfo`, `delbackup`; the Report shows whether there is a backup
* **Help** - *Backup and restore* in section 6, the commands in section 10, the backup folder and uninstall note in section 12

Tested on Poco F6 Pro, Xiaomi.eu ROM (HyperOS 3, Android 16), kernel [GKI_Kernel_SukiSU](https://github.com/nikakvo/GKI_Kernel_SukiSU), 77 Proton VPN WireGuard tunnels and a self-hosted AmneziaWG server: backup of 78 tunnels from the WebUI and the terminal, replacing it, favorites in the backup, Clear all then Restore, the zip in Import from Download, the zip opened in a file manager and in the WireGuard app, deleting the backup.

---

## 2.5

Two small touches in the Tunnels tab.

* **Clear all** (Tunnels tab, at the right above the boxes, tap twice) - deletes every imported tunnel at once, with their keys and stars, instead of one ✕ at a time. The tunnel that was on turns off (normal connection) until you import and switch one on again. Speed test results are kept
* **The dot of the tunnel that is on is green and pulses** while it is protected (orange while it connects or is paused, red when it is down), so the box of the working tunnel stands out
* Command line: `removeall`
* **Help** - *Clear all* and the dot colours in section 6, `removeall` in section 10

Tested on Poco F6 Pro, Xiaomi.eu ROM (HyperOS 3, Android 16), 78 tunnels: Clear all from the WebUI, importing the exports again, the green dot.

---

## 2.4

Your tunnels by country, favorites, and a speed test that shows which tunnels share a server.

* **Country boxes** (Tunnels tab) - a box per country with its flag, code and count (`🇧🇬 BG · 7`) above the list; tap one to see only its tunnels, tap it again (or *Show all*) to see all. The country comes from the name - the first part of two capital letters (`wg-BG-14` → BG), the same rule Auto-switch uses; names without one are in **Others**. A dot marks the box of the tunnel that is on; the page remembers the box you picked
* **The tunnel that is on stays at the top** of the list, whatever box is picked; tunnels are sorted by number (`BG-14` before `BG-100`)
* **Favorites** - a ★ on every row; your favorites are in the **Favorites** box, the first one. Deleting a tunnel removes its star, importing it again keeps it
* **WireGuard / AmneziaWG filter** above the boxes when you have both kinds
* **Speed test** - **Test** in a box measures every server address in it once: how fast the first handshake comes ("connects in") and the average ping through the server. The rows are then grouped by server address, the fastest first and marked; each group says how old its result is. Nothing is switched for you. VPN providers often run several "servers" on one machine (with Proton, `BG-14`, `BG-18`, `BG-20` and `BG-24` can share one server address and leave through different exit addresses) - the groups show which tunnels usually fail together. The test uses a second, temporary tunnel interface next to the running one; the tunnel that is on and the kill switch are not touched, and everything temporary is removed right after (also when a test is stopped)
* **Auto-switch picks smarter** - a server address that already failed in an attempt is never tried again (before, the other tunnels of that address were tried last); inside the same country and then among the others, the fastest address of the last speed test goes first
* Command line: `fav add|del <name>`, `test <country code | others | favorites>`; the Report lists favorites and the last test results
* **Help** - country boxes, favorites, filter and speed test in section 6, the new Auto-switch order in section 7, `fav` and `test` in section 10

Tested on Poco F6 Pro, Xiaomi.eu ROM (HyperOS 3, Android 16), kernel [GKI_Kernel_SukiSU](https://github.com/nikakvo/GKI_Kernel_SukiSU), 77 Proton VPN WireGuard tunnels in 21 countries and a self-hosted AmneziaWG server: boxes and flags, favorites from the WebUI and the terminal, filter, remembered box after reopening the manager, speed test of several countries, Favorites and Others (AmneziaWG) with the tunnel on, nothing left behind after a test, Auto-switch skipping the tunnels of a failed server address.

---

## 2.3

Fewer checks by default, your choice how often, and a restart button.

* **Check every: 5 s, 30 s or Off** (Settings, new) - how often the tunnel is pinged. **30 s** is the new default (120 pings an hour instead of 720; a dead tunnel is found in about 40 seconds). **5 s** is the 2.2 behaviour (found in about 10 seconds). **Off** sends no pings at all: only WireGuard's own 3-minute rule watches the tunnel, the self-healing and the notification still work, just later. A missed ping is tried again at once before anything happens; a recovery in progress, a network change and the screen coming on still check at once. Battery / Always works with every interval
* **Restart WG Shield** (Settings → Maintenance, tap twice) - stops the watchdog, builds the tunnel again with a new connection to the server and starts the watchdog again, for when something looks stuck. A few seconds, no reboot; the tunnel, settings, a pause or "off" stay as they are, and the kill switch keeps blocking meanwhile
* Command line: `set checks 5|30|off`, `restart`
* Status file: new key `checks=` (all other keys unchanged)
* **Help** - *Check every* in section 7, `set checks` and `restart` in section 10, *Something looks stuck* in Troubleshooting

Tested on Poco F6 Pro, Xiaomi.eu ROM (HyperOS 3, Android 16), kernel [GKI_Kernel_SukiSU](https://github.com/nikakvo/GKI_Kernel_SukiSU), Proton VPN WireGuard: default 30 s interval, server blocked with 30 s, 5 s and Off (restarts, switch to another tunnel), Restart from the WebUI and from the terminal (watchdog keeps running after the terminal is closed), Restart while paused, normal use without false alarms.

---

## 2.2

A tunnel that stops working is noticed within seconds and fixed by itself.

* **Noticed within about 10 seconds** - every 5 s the module pings through the tunnel (1.1.1.1, then 9.9.9.9, never around it). No answer to two tries = the tunnel does not work - until now that showed only after WireGuard's own 3 minutes without a handshake (still there as a second check). Only an answer counts: traffic coming in alone does not prove that the way out works. A server that never answers a ping is not called dead for that
* **Self-healing** - a dead tunnel is restarted twice at once (new handshake from a new port, a host-name server looked up again), 10 seconds per step. A step counts as fixed only when an answer comes back through the tunnel, not just a handshake. The kill switch holds the whole time
* **Auto-switch on failure** (Settings, off by default) - if the restarts do not help, your other tunnels are tried, at most 5: first the same country (`wg-BG-14` → the other `*-BG-*` tunnels), then any other; tunnels on another server address first. The first one that answers stays on. Nothing helped: back to the tunnel you picked, which stays down and keeps being checked
* **One notification** (Settings, on by default) when a switch to another tunnel was needed or nothing helped, saying what was tried - so you know you have no internet without opening the manager. When the tunnel answers again, it is replaced with that news. **Send a test notification** shows how it looks. Posted through Android's shell, no extra app
* **Checks profile** (Settings) - **Battery** (default): checks only while the screen is on, nothing at all with the screen off, and a check the moment the screen comes on. **Always**: day and night, for devices on your hotspot or apps that work in the background. A recovery that has started is always followed to the end
* Switching a tunnel yourself, pausing or turning it off stops a recovery at once; a new network starts a new attempt
* **WebUI** - banner and Dashboard → Tunnel → *Self-healing* show the step (restart 1 of 2, trying wg-BG-28, checking it answers, nothing helped); new states *Recovering* and *Checking*
* **Help** - Self-healing, Checks profile and Notification in section 7, *No notification* in Troubleshooting
* Command line: `set autoswitch 0|1`, `set notify 0|1`, `set profile battery|always`, `notifytest`; the Report shows a recovery in progress
* Status file: new keys `recover=`, `recover_from=`, `profile=`, `autoswitch=`, `notify=`; reason `no_answer` (all other keys unchanged)

Tested on Poco F6 Pro, Xiaomi.eu ROM (HyperOS 3, Android 16), kernel [GKI_Kernel_SukiSU](https://github.com/nikakvo/GKI_Kernel_SukiSU), Proton VPN WireGuard: server blocked (one and both server addresses of a country) with Auto-switch off and on, restart that fixes it, switch to another tunnel, nothing helps + notification, back up + notification, Battery profile with the screen off and on, Always profile with the screen off, normal use without false alarms.

---

## 2.1-r1

LAN Cloak joins the networking set.

* **LAN Cloak row** in Dashboard → Networking set: shows whether [LAN Cloak Arm64](https://github.com/nikakvo/lan-cloak-arm64) is installed and what it does right now (cloaked, off, error, disabled). LAN Cloak hides what the Wi-Fi network itself sees of the phone; the tunnel covers the rest. WG Shield only reads LAN Cloak's status - routing, kill switch and tunnels are unchanged
* **WebUI opens quickly every time** - after closing and quickly reopening it, the page could wait several seconds before showing anything. The root manager sometimes drops the page's very first command; the page now asks again after a moment instead of waiting for the lost answer
* The report (`ctl.sh diag`) lists LAN Cloak with the other modules
* Help → *With the other modules of the set* and the README describe the five modules

---

## 2.1

Nothing goes around the tunnel when the network changes.

* **Every internet network goes through the tunnel** - until now only the network Android used at the moment did. Android keeps more than one network up: mobile data stays connected in the background while you are on Wi-Fi, and a new Wi-Fi is up for a few seconds before Android uses it. Apps and Android itself send traffic over such a network on purpose - Google's push service connected over a new Wi-Fi a split second after Android had checked it, outside the tunnel. Now that traffic goes through the tunnel as well, and a new network is caught the moment Android creates it
* **Android's network check and the hotel / airport login page stay on their network** - only these two never go through the tunnel (on every network), so a broken Wi-Fi is never taken for a working one and a captive portal login page can open
* **Carrier services untouched** - IMS (VoLTE, Wi-Fi calling) and MMS-only networks keep Android's routing, as before
* **Network changes followed at once** - the watchdog watches Android's network rules and acts the moment they change, instead of on its next check (up to 10 s)
* **No gap while rules change** - new rules are in place before the old ones go, so the kill switch never opens for a moment; rules are set in one go (faster) and checked afterwards
* **Rules of a network that is gone are always removed** - they are written with the table number, which stays valid after Android forgets the network's name
* **WebUI** - opens faster (the tunnel list is read only when a file changed); Dashboard → Tunnel → *Other networks* shows what goes where
* **Report** - lists every network with where an app's and Android's traffic bound to it goes
* Status file: new key `nets=` (all other keys unchanged)

Tested on Poco F6 Pro, Xiaomi.eu ROM (HyperOS 3, Android 16), kernel [GKI_Kernel_SukiSU](https://github.com/nikakvo/GKI_Kernel_SukiSU): Proton VPN WireGuard on Wi-Fi with mobile data in the background, Wi-Fi switched off and on many times (captured with tcpdump: only Android's network check on the Wi-Fi, nothing else), calls, SMS, Telegram calls, hotspot devices through the tunnel (VPN Hotspot 1.0-r15), DNS through DNSCrypt Proxy, kill switch.

---

## 2.0

AmneziaWG tunnels, next to WireGuard.

* **AmneziaWG** - a config with AmneziaWG settings (`Jc`, `Jmin`, `Jmax`, `S1`-`S4`, `H1`-`H4`, `I1`-`I5`, `HeaderProtectionKey`, `ContentPaddingAddition`, `RandomTrailers` and the rest of AmneziaWG 3.1) is run as an AmneziaWG tunnel; any other config stays plain WireGuard, exactly as before. No switch to set: the type is read from the file
* **Same tunnel, same protection** - both types use `wgs0`, the same routing, kill switch, pause and boot guard, and work the same with DNSCrypt Proxy and VPN Hotspot (no update of those needed). Switching between a WireGuard and an AmneziaWG tunnel creates `wgs0` again with the other type; the kill switch stays closed meanwhile
* **`awg` tool** - amneziawg-tools 3.1.20260812, static arm64, next to `wg` in `system/bin/`
* **Kernels without AmneziaWG** - WireGuard tunnels work as usual. AmneziaWG tunnels can be imported, but their switch is greyed out and the row says *AmneziaWG is not in this kernel*; if one was active, it shows *error* with a direct connection. The installer says whether the kernel has AmneziaWG
* **HeaderProtectionKey** is checked on import like the other keys and never shown: not in the WebUI, the log, the status or the Report (which hides it from `awg show`)
* **WebUI** - *AWG* badge on AmneziaWG tunnels, *Type* row on the Dashboard (WireGuard / AmneziaWG with the kernel's AmneziaWG version), clearer error banners; Help explains AmneziaWG
* **Status file** - new key `type=wireguard|amneziawg` (all other keys unchanged)
* Manager description shows *(AmneziaWG)* while such a tunnel runs
* Texts use a plain hyphen instead of the long dash

Tested on Poco F6 Pro, Xiaomi.eu ROM (HyperOS 3, Android 16), kernel [GKI_Kernel_SukiSU](https://github.com/nikakvo/GKI_Kernel_SukiSU) with AmneziaWG 3.1.20260812 built in: a self-hosted AmneziaWG 3.1 server and Proton VPN WireGuard configs, switching between them, Telegram and normal calls, SMS, hotspot devices through the tunnel (VPN Hotspot 1.0-r15), DNS through DNSCrypt Proxy 2.1.18-r23, kill switch.

---

## 1.0-r4

One folder for everything.

* **One folder.** Settings (`/data/adb/wg-shield.conf`) and the runtime state (`/data/adb/wg-shield-state/`) used to sit next to `/data/adb/wg-shield/`. Now everything is inside it: `settings.conf`, `tunnels/` (unchanged), `logs/` and `state/`. The update moves everything at the first boot and keeps any change made between flashing and rebooting. Tunnels and keys stay where they were
* **Status file** for the other modules is now `/data/adb/wg-shield/state/status`. VPN Hotspot 1.0-r15 and DNSCrypt Proxy 2.1.18-r23 read it there. While an older VPN Hotspot (or DNSCrypt) is installed, WG Shield also keeps a copy at the old place, so hotspot devices keep going through the tunnel; once both are updated the old folder is removed
* Reads VPN Hotspot's status from its new folder too (Networking set row)
* README: command-line examples use the full form `su -c '/system/bin/sh …/ctl.sh …'`

---

## 1.0-r3

Works with DNSCrypt Proxy Arm64 2.1.18-r22.

* **DNSCrypt row in Networking set** - DNSCrypt Proxy r22 keeps all its files in one folder, `/data/adb/dnscrypt-proxy/`. WG Shield now reads its state and IP mode from there (and still from the old places of older versions), so the row shows *working* again instead of *unknown*
* **IPv6 follows DNSCrypt's IP mode again** - DNSCrypt r22's *IPv4 only* keeps IPv6 on in the kernel (the carrier's VoLTE network needs it) and blocks it in its firewall instead. WG Shield used to read "kernel IPv6 on" as "the phone has IPv6" and put the tunnel's IPv6 on `wgs0` (nothing leaked - DNSCrypt's firewall dropped it - but the Dashboard said *through the tunnel*). It now reads DNSCrypt's IP mode too: in IPv4 only, IPv6 is *off on this phone* and the tunnel carries IPv4 only, as before

Tested on Poco F6 Pro, Xiaomi.eu ROM (HyperOS 3, Android 16), kernel [GKI_Kernel_SukiSU](https://github.com/nikakvo/GKI_Kernel_SukiSU), with DNSCrypt Proxy 2.1.18-r22.

---

## 1.0-r2

**Module**
- New card banner in the root manager (SukiSU-Ultra and other managers that support module banners).

No functional changes - tunnel, kill switch and WebUI work exactly as in 1.0-r1. Updating is optional.

Tested on Poco F6 Pro, Xiaomi.eu ROM (HyperOS 3, Android 16), kernel [GKI_Kernel_SukiSU](https://github.com/nikakvo/GKI_Kernel_SukiSU) (WireGuard built in), with Proton VPN WireGuard configs. Part of a set with DNSCrypt Proxy Arm64, ipset-arm64 and VPN Hotspot Arm64.

---

## 1.0-r1

First release. An always-on kernel WireGuard tunnel for the phone, without an app.

* **Kernel WireGuard, invisible to Android** - one interface (`wgs0`) and plain policy routing in front of Android's own rules (priorities 5000–5021, table 51820). No `VpnService`, no netd VPN network: that is what the WireGuard app does in root mode, and on the test phone it broke Telegram calls (no UDP through the tunnel). With WG Shield, Telegram calls, normal calls, SMS and MMS work with the tunnel up
* **Tunnels** - import the WireGuard app's export zip or single `.conf` files from Download (WebUI or `ctl.sh import`). Proton VPN configs work as downloaded: `DNS`, `PostUp`, `Table` and comments are ignored, a missing `PersistentKeepalive` becomes 25 s. Keys are checked on import (a key replaced by `*****` is refused with the reason in the log) and never shown anywhere
* **One switch per tunnel** - one on at a time, the interface stays `wgs0`; all off = your normal connection
* **Kill switch** (on by default) - a tunnel that is on but gets no handshake for 180 s (WireGuard's own limit) is *down*: no internet at all, never the plain connection. An `unreachable` route under the tunnel's route keeps it closed even if the interface disappears. When a tunnel was on at shutdown, traffic is blocked from early boot until it is up
* **Turning it off is not a failure** - off, pause (15 min / 1 h / 4 h) and "cannot be built at all" (error) give the normal connection
* **IPv4 and IPv6** - a tunnel with an IPv6 address and `::/0` carries IPv6 too; without it, the phone's IPv6 is blocked while the tunnel is on, so nothing goes around it. Follows DNSCrypt Proxy's IP mode: in `ipv4` mode the tunnel carries IPv4 only; switching to `dual` or `compat` is picked up within seconds
* **Follows the network** - Wi-Fi ↔ mobile data, and Android's new network number on every reconnect, within seconds. Traffic bound to other networks (IMS / VoLTE, MMS) keeps Android's routing; the Wi-Fi LAN and hotspot devices stay local
* **Host-name endpoints** (e.g. a home server on dynamic DNS) - looked up with Quad9 outside the tunnel when it starts, and again when it stops answering
* **Steps aside for VPN apps** - while WireGuard, Proton VPN, v2rayNG or any other Android VPN is connected, WG Shield pauses and comes back when it disconnects
* **Watchdog** - every 10 s (2 s during the first minute after boot); repairs rules others remove, quiet during shutdown, log with boot-relative times before the clock is set
* **Status file for the other modules** - `/data/adb/wg-shield-state/status`; VPN Hotspot (1.0-r13) routes hotspot devices through the tunnel, DNSCrypt Proxy (2.1.18-r20) shows it
* **WebUI** - route strip, exit address on demand, tunnels with switches, import from Download and delete the export, kill switch, pause, log, report without keys, help
* **Action button** - tunnel on / off from the root manager
* **CLI** - `ctl.sh status | list | import | up | switch | down | remove | pause | resume | set killswitch | log | diag`
* **`wg`** - wireguard-tools v1.0.20250521, static arm64, reproducible with `build.sh`

### Development builds (tested on device, not published)

* Stage 0: manual prototype - policy routing instead of a netd VPN; Telegram call, normal call, SMS, Wi-Fi ↔ mobile and kill switch confirmed
* Stage 1: module core, CLI, watchdog, boot guard, automatic pause for VPN apps
* Stage 2: WebUI and Help; import of single `.conf` files, host-name endpoints; skipped imports logged with the reason
* Stage 3: IPv6 through the tunnel; key check on import; `wg` errors logged with keys cut out; status for VPN Hotspot and DNSCrypt Proxy; a route animation that no longer stalls while the page refreshes
