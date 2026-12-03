/// Returns whether [imagePath] belongs to the exact expected executable.
/// When the expectation is an absolute path, the full path must match. Bare
/// executable names remain supported for the installed companion app.
bool matchesEmergencyProcess(String imagePath, String expectedExecutable) {
  final String separator = String.fromCharCode(92);
  final String normalizedPath = imagePath
      .replaceAll('/', separator)
      .toLowerCase();
  final String normalizedExpected = expectedExecutable
      .replaceAll('/', separator)
      .toLowerCase();
  if (normalizedExpected.isEmpty) return false;
  if (normalizedExpected.contains(separator)) {
    return normalizedPath == normalizedExpected;
  }
  return normalizedPath.split(separator).last == normalizedExpected;
}
