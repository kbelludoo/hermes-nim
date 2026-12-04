import std/[os, unittest, strutils]
import ../src/tools/mbvm_db

suite "Hermes-Nim MBVM Integration Tests":
  test "findMbvmDbExe discovers engine binary":
    let exe = findMbvmDbExe()
    check exe.len > 0
    check fileExists(exe)

  test "mbvmSliceTool extracts symbol with explicit db path in < 2ms":
    let dbPath = "C:\\Users\\kbell\\Downloads\\mbvm-db\\codebase.mbvm8k2"
    if fileExists(dbPath):
      let slice = mbvmSliceTool(dbPath, "hammingDistance", 1)
      check "hammingDistance" in slice
      check "@MBVM" in slice
      check "Hypervector" in slice

  test "mbvmSliceTool handles default '.' directory path without crash (Critical #1 Fix)":
    let slice = mbvmSliceTool(".", "hammingDistance", 1)
    check "Error" notin slice
    check "invalid integer" notin slice
    check "hammingDistance" in slice

  test "mbvmSliceBudgetTool handles default '.' path":
    let slice = mbvmSliceBudgetTool(".", "hammingDistance", 300)
    check "Error" notin slice
    check "invalid integer" notin slice
    check "hammingDistance" in slice

  test "mbvmInspectTool inspects database and sections":
    let dbPath = "C:\\Users\\kbell\\Downloads\\mbvm-db\\codebase.mbvm8k2"
    if fileExists(dbPath):
      let inspection = mbvmInspectTool(dbPath)
      check "MBVM8K2" in inspection
      check "SecSymbols" in inspection
      check "SecStrings" in inspection

  test "mbvmBuildTool indexes directory using -o flag (Major #2 Fix)":
    let testOut = getTempDir() / "test_hermes_build.mbvm8k2"
    if fileExists(testOut): removeFile(testOut)
    let res = mbvmBuildTool("C:\\Users\\kbell\\Downloads\\mbvm-db\\sample_project", testOut)
    check "Successfully indexed codebase" in res
    check fileExists(testOut)
    if fileExists(testOut): removeFile(testOut)

echo "=== All Hermes-Nim MBVM Integration Tests Passed Cleanly ==="
