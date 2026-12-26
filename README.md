<img src="images/icon.png" width="96" alt="PopShare icon">

# PopShare

Select something on your Mac and share it from a small bar right next to it.

![The share bar next to selected text](images/text.png)

Right-click an image or a link to share that too.

![The share bar next to an image](images/image.png)

Works with AirDrop, Messages, WhatsApp, Mail, Notes, Claude and Brave Search.

## Install

Needs macOS 13 or later and Apple's free Command Line Tools.

    git clone https://github.com/aadev151/popshare.git
    cd popshare
    bash build.sh

Then turn on PopShare in System Settings > Privacy & Security > Accessibility. You need to do this again after every rebuild.

## Clipboard

PopShare reads your selection directly when it can. If an app doesn't allow that, it copies only after you click a button, then puts your clipboard back.
