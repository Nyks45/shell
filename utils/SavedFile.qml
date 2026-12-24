pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io

// What a service kept in a JSON file. One that can't be read is copied aside first: the next change
// writes the file again, and what was in it would be gone.
Singleton {
    function parse(file: FileView, fallback: var): var {
        const text = file.text();
        if (!text.trim())
            return fallback;
        try {
            return JSON.parse(text) ?? fallback;
        } catch (e) {
            console.warn(`${file.path} can't be read (${e.message}): kept as ${file.path}.broken`);
            Quickshell.execDetached(["cp", "--", file.path, `${file.path}.broken`]);
            return fallback;
        }
    }
}
