# Security policy

## Supported versions

| Version | Security support |
| --- | --- |
| Latest `0.x` release | Supported during the pre-1.0 series. |
| Earlier `0.x` releases | Upgrade to the latest release for fixes. |
| `1.x` | The latest `1.x` release will be supported once `1.0.0` ships. |

## Privilege model

Kestrel needs the `com.apple.security.hypervisor` entitlement to create and
run VMs via Hypervisor.framework. The framework enforces the stage-2 IPA
mappings and their access permissions. Guest access to host-backed disk and
network resources goes through devices implemented in the Kestrel process.
Those device paths are part of the host-side isolation boundary.

Kestrel's ad-hoc signing plist contains only the hypervisor entitlement.
Apple restricts `com.apple.vm.networking` to approved developers. Including
it in the ad-hoc plist would fail to grant that capability and could prevent
the binary from launching. `--net user` uses vmnet shared NAT and requires
host vmnet permission, typically elevated privileges for this build.
`--net loopback` uses an in-process backend and works without elevation.
See [Apple's vmnet entitlement documentation](https://developer.apple.com/documentation/BundleResources/Entitlements/com.apple.vm.networking).

`--gdb` binds to IPv4 loopback (`127.0.0.1`) only. The stub has no client
authentication. While it is enabled, local clients that can connect can
inspect and modify guest registers and RAM.

## Reporting a vulnerability

Report vulnerabilities privately through
[GitHub Security Advisories](https://github.com/itssuross/kestrel/security/advisories/new).
Include the affected Kestrel version or commit, macOS version, Apple Silicon
model, relevant configuration, observed impact, and sanitized evidence.
Keep vulnerability details in the private advisory while maintainers triage
the report and coordinate disclosure.

The project aims to acknowledge reports within five business days and
provide an initial assessment or status update within 14 calendar days.
Maintainers will coordinate fix and disclosure timing in the advisory.
