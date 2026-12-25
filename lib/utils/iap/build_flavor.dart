/// Whether this is an official store build, which sells Base and Pro.
///
/// Off unless a build asks for it with `--dart-define=STORE_BUILD=true`, so a
/// build from source has every feature unlocked: no trial, no daily limits, no
/// paywall, and no store or licence service is contacted.
const bool isStoreBuild = bool.fromEnvironment('STORE_BUILD');
