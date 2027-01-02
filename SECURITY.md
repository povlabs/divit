# Security

Divit keeps notes on your device, and in your own iCloud if you turn sync on. If you find a way for them to reach anyone else, or a way past a notebook lock, please report it privately.

Don't use a public issue. Open the repository's [Security](https://github.com/povlabs/divit/security) tab and choose **Report a vulnerability**. Say what you did, what happened, and which device and version you have. Leave out notes you'd rather not share.

A lock doesn't encrypt a notebook's files beyond what the system does for every app, and iCloud copies and the backups you make in Settings hold locked notebooks like any other. That is by design.

Automatic backups are different: locked notebooks go into them encrypted, each in a file of its own, with a backup password you set. How many there are, their sizes, their random IDs and the days you wrote in them can still be seen. The password stays in this device's Keychain. Nobody can recover it, and without it the locked notebooks in those backups can't be opened.
