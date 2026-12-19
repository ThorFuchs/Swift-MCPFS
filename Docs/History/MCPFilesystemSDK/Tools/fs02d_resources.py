# SPDX-License-Identifier: Apache-2.0
"""Package emitted SwiftPM resources, preserving the R3-proven layout."""
import hashlib
import json
from pathlib import Path
import shutil
import stat

MCP = 'Swift-MCP-SDK_MCPProtocol.bundle'
JSONSCHEMA = 'Swift-JSON_JSONSchema.bundle'
MCP_BLOBS = {'LICENSE': '4a93985763241755401a10678395303de4e720ba',
             'schema.json': '213c58f6d9a1c2ce6ad055afe90bbdb095a29ee8'}
JSON_BLOBS = {
    'Provenance.json': '2311d78deef821afb6b14cee03f52c1aa3e26d77',
    'meta/applicator.json': 'ca69923096f3a2e4fe5eb8152a92d87d146cf021',
    'meta/content.json': '2f6e056a9ac2399582eaf05985a26acf9161f213',
    'meta/core.json': 'dfc092d9646e1ea89e4d771bfcf2a4ca87eeac75',
    'meta/format-annotation.json': '51ef7ea118c34e8ac3da66c973bae02b9e8325d8',
    'meta/format-assertion.json': '5e73fd7571e504990f7a055da960056f07dcdb19',
    'meta/meta-data.json': '05cbc22afde5ebe6ba84957ca412277bde1e4b08',
    'meta/unevaluated.json': '5f62a3ffa20be07dc813d6b8a154fa8451d0dc61',
    'meta/validation.json': '606b87ba2ec213d63b9e2035a6acc4edcb4b8357',
    'schema.json': 'd5e2d31c3c88e61f4c204cb6616887bba7e105dd',
}
SWIFT_JSON_MANIFEST = 'b6bda753583637c2bf01b5d4a85306920f26a36b'


def require(ok, label):
    if not ok:
        raise RuntimeError(label)


def blob(path):
    raw = path.read_bytes()
    return hashlib.sha1(b'blob ' + str(len(raw)).encode() + b'\0' + raw).hexdigest()


def sha(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def inventory(root):
    require(root.is_dir() and not root.is_symlink() and root.resolve(strict=True) == root, 'invalid resource directory')
    rows = {}
    for p in root.rglob('*'):
        info = p.lstat()
        require(not stat.S_ISLNK(info.st_mode) and (stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode)), 'unsafe resource node')
        if stat.S_ISREG(info.st_mode):
            rows[p.relative_to(root).as_posix()] = sha(p)
    return rows


def verify_payload(source, emitted, expected_blobs):
    source_inventory = inventory(source)
    require(source_inventory.keys() == expected_blobs.keys(), 'source resource inventory mismatch')
    require(all(blob(source / p) == h for p, h in expected_blobs.items()), 'source resource Git blob mismatch')
    require(inventory(emitted) == source_inventory, 'emitted resource payload mismatch')
    return source_inventory


def package_resources(products, scratch, source, swift_json, destination, evidence):
    # This candidate targets the exact observed 6.4.2 ARM64 build engine.
    require(products == scratch / 'out/Products/Release-linux-aarch64', 'unexpected release product path')
    require(blob(swift_json / 'Package.swift') == SWIFT_JSON_MANIFEST, 'Swift-JSON manifest drift')
    bundles = {p.name: p for p in products.iterdir() if p.name.endswith(('.bundle', '.resources'))}
    require({MCP, JSONSCHEMA} <= bundles.keys(), 'required emitted bundles missing')
    details = {}
    try:
        for name, origin in sorted(bundles.items()):
            actual = inventory(origin)
            require(actual, 'empty resource bundle: ' + name)
            record = {'origin': str(origin), 'files': actual, 'sourceVerified': False}
            details[name] = record
            if name in (MCP, JSONSCHEMA):
                if name == MCP:
                    payload = 'Resources'
                    expected = source / 'Sources/MCPProtocol/Resources'
                    blobs = MCP_BLOBS
                    project, target = 'Swift-MCP-SDK.build', 'MCPProtocol-t.build'
                else:
                    payload = 'Draft2020-12'
                    expected = swift_json / 'Sources/JSONSchema/Resources/Draft2020-12'
                    blobs = JSON_BLOBS
                    project, target = 'Swift-JSON.build', 'JSONSchema-t.build'
                accessor = scratch / 'out/Intermediates.noindex' / project / 'Release-linux-aarch64' / target / 'DerivedSources/resource_bundle_accessor.swift'
                require(accessor.is_file() and not accessor.is_symlink() and accessor.resolve(strict=True) == accessor
                        and accessor.stat().st_size > 0, 'missing emitted release accessor')
                record['accessor'] = str(accessor)
                record['accessorSHA256'] = sha(accessor)
                record['accessorSource'] = accessor.read_text()
                record['payload'] = verify_payload(expected, origin / payload, blobs)
                require(set(actual) == {'Info.plist'} | {payload + '/' + p for p in record['payload']},
                        'unexpected frozen bundle member')
                record['sourceVerified'] = True
            else:
                # The wider HTTP graph may emit additional bundles. Preserve
                # every emitted file and identify them for independent review;
                # no claim of source-level qualification for unknown payloads.
                record['reviewRequired'] = True
            target_dir = destination / name
            require(not target_dir.exists() and not target_dir.is_symlink(), 'bundle collision')
            shutil.copytree(origin, target_dir)
            require(inventory(target_dir) == actual, 'relocated resource drift')
    finally:
        with evidence.open('x') as out:
            json.dump(details, out, indent=2, sort_keys=True)
            out.write('\n')
    return details
