# External runtime composition fixture

The SDK independence workflow copies this fixture into a new Zig project and generates its local SDK dependency. It registers a nonofficial scripting provider, invokes its entry script, and verifies that unrelated installed shared libraries are not loaded. An explicitly requested but uninstalled native package must fail.
