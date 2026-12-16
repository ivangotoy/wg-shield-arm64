### Fork fixes after 2.10.1-ci33

* **The module card's pause end is the time alone** - *Paused until 02:00 · direct connection* also for a pause that ends after midnight; the word *tomorrow* stayed on the card after midnight had passed
* **The manager's update dialog shows only this release's notes** - `update.json` names `RELEASE_NOTES.md`, which each release writes with its own section of this changelog, instead of the whole changelog
