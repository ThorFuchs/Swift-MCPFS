# SPDX-License-Identifier: Apache-2.0
"""Apply a three-file observer/fixture overlay exclusively to a verified export."""
import difflib
from pathlib import Path

R = Path("Experimental/MCPFilesystemRuntime")
FIXTURE = str(R / "Sources/MCPFSRuntimeHTTPFixture/main.swift")
RUNTIME = str(R / "Sources/MCPFilesystemRuntime/LinuxHTTPMountRuntime.swift")
TRANSPORT = str(R / "Sources/MCPFilesystemRuntime/RetiringHTTPTransport.swift")
INPUTS = {
    FIXTURE: "200aa39fcdff45ddfa0746824aa6c4db7795038a",
    RUNTIME: "c6be12332388af3d9fe12e42bba4e1df7869a225",
    TRANSPORT: "d178ad4c821654ab4988f63a2cf36509ca805101",
}
PROVIDER = str(R / "Tools/qualification/watch/CacheFixture.swift")


def change(text, old, new):
    if text.count(old) != 1:
        raise ValueError("observer anchor drift: " + old)
    return text.replace(old, new, 1)


def observer(text):
    text = change(text, "try await backend.monitorResourceChanges { change in", r'''try await backend.monitorResourceChanges(onAcknowledged: {
                w1Observe("ACK")
            }) { change in''')
    for anchor, note in (("try await fs.invalidate(mount: name, uri: uri)", "UPDATED"),
                         ("try await fs.invalidate(mount: name)", "ALL"),
                         ("case .catalogChanged: await fs.shutdown()", "CATALOG")):
        text = change(text, anchor, anchor + '\n                    w1Observe("' + note + '")')
    text = change(text, "            await fs.shutdown()\n            throw error",
                  r'''            await fs.shutdown()
            if (error as? ResourceFidelityError) == .watchEnded {
                w1Observe("ENDED")
            } else if error is CancellationError {
                w1Observe("CANCELLED")
            } else {
                w1Observe("ERROR " + String(reflecting: error))
            }
            throw error''')
    return text + r'''
// Test export only. A single record per callback, after the operation under test.
func w1Observe(_ label: String) {
    Foundation.FileHandle.standardError.write(Data(("WATCH_" + label + "\n").utf8))
}
'''


def transport(text):
    text = change(text, "            try await base.exchange(request) { frame in",
                  '''            if request.method == "subscriptions/listen" { w1Observe("LISTEN") }
            try await base.exchange(request) { frame in''')
    return change(text, "        } catch {\n            if !Task.isCancelled",
                  '''            if request.method == "subscriptions/listen" { w1Observe("RETURN") }
        } catch {
            if request.method == "subscriptions/listen" {
                w1Observe("THROW " + String(reflecting: error))
            }
            if !Task.isCancelled''')


def derive(b, pristine, rows):
    sources = {}
    derived = dict(rows)
    patch = []
    provider = (pristine / PROVIDER).read_bytes()
    b.req(b.blob(provider) == rows[PROVIDER]["blob"], "provider drift")
    for name, oid in INPUTS.items():
        path = pristine / name
        before = path.read_text()
        b.req(not path.is_symlink() and rows[name] == {"mode": "100644", "blob": oid}
              and b.blob(before.encode()) == oid, "observer input " + name)
        after = (provider.decode() if name == FIXTURE else
                 observer(before) if name == RUNTIME else transport(before))
        derived[name] = {"mode": "100644", "blob": b.blob(after.encode())}
        sources[name] = after
        patch.extend(difflib.unified_diff(before.splitlines(True), after.splitlines(True),
                                          "a/" + name, "b/" + name))
    b.req({name for name in rows if rows[name] != derived[name]} == set(INPUTS), "observer scope")
    return derived, sources, "".join(patch)


def install(b, export, rows, evidence):
    b.req(export.name == "Swift-MCP-SDK" and export.parent == evidence.parent
          and not (export / ".git").exists(), "qualification export only")
    b.verify_source(export, rows, seeded=True)
    derived, sources, patch = derive(b, export, rows)
    (evidence / "observer.patch").write_text(patch)
    for name, source in sources.items():
        (export / name).write_text(source)
    b.verify_source(export, derived, seeded=True)
    return derived
