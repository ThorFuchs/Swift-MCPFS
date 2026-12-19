# ``MCPFilesystemHost``

Mount plans, the `swift-mcpfs` command line and the mount lifecycle.

## Overview

`MCPFilesystemHost` parses and validates what a user asks to mount
(``MountPlan``), admits HTTP servers and their credentials
(``HTTPRuntimeAdmission``), and runs one mount generation from discovery to
unmount (``MountGeneration``). Parsing never touches the network, the
filesystem or the environment.

A generation makes exactly one attempt: it acquires every server, discovers
every catalog, prepares and hands off the mount, serves it, and then retires,
closes and finalizes in that order. It never reconnects or replays. Its
``MountRunReceipt`` records each stage without endpoints, credentials or
error text.

## Topics

### Plans and the command line

- ``MountPlan``
- ``PlanError``
- ``CommandSurface``
- ``CLIAction``
- ``CLIError``
- ``InvocationInput``

### Admission

- ``HTTPRuntimeAdmission``
- ``HTTPRuntimeServer``
- ``HTTPRuntimeAdmissionError``

### Mount lifecycle

- ``MountGeneration``
- ``OwnedServer``
- ``OwnedMount``
- ``MountRunReceipt``
- ``MountStop``
- ``SessionTerminal``
