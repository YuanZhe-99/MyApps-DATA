# lib/src/replica/module_timeline.dart

`capture(beforeRestore: true)` marks newly saved protection points in the manifest. `list` checks for missing segments and exposes `beforeRestore` on each point. A reused, unchanged point keeps its original label.

`ModuleTimeline` allows an application with a file-backed store to create format 3 points in `backups/timeline-v3/`. `capture` runs `_capture` in an isolate. It splits the registered modules, compares the current rows against the latest validated point, and writes a compressed checkpoint or delta plus referenced images. The source files are read again to detect concurrent edits. Unchanged input reuses the previous point. The adapter still reads the full source during capture.

`list` and `_entries` expose `ModulePoint` metadata. The displayed size counts the manifest and final segment, excluding shared images. `_root`, `owns` and `blob` constrain archive paths. `bundle` validates the chain and media before reconstructing module text in memory. `delete` and `_remove` retain all objects required by surviving manifests. `_locked` excludes conflicting writers. A corrupt point prevents automatic reclamation.
