<p align="center"><img src="docs/icon.png" alt="The Shelfy icon" width="128"></p>

<h1 align="center">Shelfy</h1>

**A small shelf for files, in the Mac's menu bar.** Drag files onto it, go where you need them, and drag them out again.

<p align="center"><img src="docs/shelfy.png" alt="Shelfy with a stack of files, a free place and a single file" width="640"></p>

- **Opens by itself** under its menu bar icon when you start dragging a file.
- **Places and stacks.** Drop files on different places, or on the same place to make a stack. Drag a whole stack out, or click it and take one file.
- **Five sizes.** The zoom buttons, or `+` and `-`, make the drop areas bigger.
- **Preview.** Click the shelf, point at a file and press space.
- **Screenshots**, if you want: new ones gather in one stack. Works with macOS screenshots and with CleanShot X. Switch it on in the right-click menu.
- **Remembers.** Files stay on the shelf after a restart. "Bring Back Last Files" returns what you removed last.

## Your files stay yours

Shelfy never moves or changes a file: a drag out makes a copy. It has no network code and collects nothing. It is a native app of a few hundred lines, and uses about 15 MB of memory.

macOS may ask to allow a folder the first time a file comes from it.

## Install

You need macOS 14 or newer and Apple's Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/Geek-Partners/shelfy.git
cd shelfy
./build.sh
cp -R build/Shelfy.app /Applications/
open /Applications/Shelfy.app
```

macOS asks for folder permissions again after you build a new version, unless you sign it with a certificate of your own (see `build.sh`).

## Tests

```bash
build/Shelfy.app/Contents/MacOS/Shelfy --self-test /tmp/shelfy-pictures
```

It checks drops, stacks, sizes and screenshots with its own temporary files, and saves pictures of the shelf.

## License

[MIT](LICENSE). Made with care by [Geek Partners](https://geek.partners) 🐙
