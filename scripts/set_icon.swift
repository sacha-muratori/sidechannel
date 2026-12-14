// Gives a file the icon from an .icns file, as Finder shows it.
// Usage: swift scripts/set_icon.swift icon.icns file
import AppKit

let args = CommandLine.arguments
guard args.count == 3, let image = NSImage(contentsOfFile: args[1]) else {
    print("usage: set_icon.swift icon.icns file")
    exit(1)
}
exit(NSWorkspace.shared.setIcon(image, forFile: args[2], options: []) ? 0 : 1)
