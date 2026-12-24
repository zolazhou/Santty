fastlane documentation
----

# Installation

Make sure you have the latest version of the Xcode command line tools installed:

```sh
xcode-select --install
```

For _fastlane_ installation instructions, see [Installing _fastlane_](https://docs.fastlane.tools/#installing-fastlane)

# Available Actions

## iOS

### ios certificates

```sh
[bundle exec] fastlane ios certificates
```

Fetch iOS signing certificates and provisioning profiles

### ios update_certificates

```sh
[bundle exec] fastlane ios update_certificates
```

Create or repair iOS signing certificates and provisioning profiles

### ios prepare_release

```sh
[bundle exec] fastlane ios prepare_release
```

Generate workspace and apply iOS release signing

### ios build

```sh
[bundle exec] fastlane ios build
```

Archive and export the iOS application

### ios beta

```sh
[bundle exec] fastlane ios beta
```

Build and upload an iOS beta build to TestFlight using the version from SanttyiOS/Version.xcconfig

----

This README.md is auto-generated and will be re-generated every time [_fastlane_](https://fastlane.tools) is run.

More information about _fastlane_ can be found on [fastlane.tools](https://fastlane.tools).

The documentation of _fastlane_ can be found on [docs.fastlane.tools](https://docs.fastlane.tools).
