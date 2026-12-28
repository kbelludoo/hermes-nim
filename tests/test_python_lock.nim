import std/[unittest, os, tables, strutils, json]
import ../src/config, ../src/memory, ../src/tools/registry

suite "Python lock: Nim always by default":
  test "config defaults to allowPython=false, explicit flag turns it on":
    let env = initTable[string, string]()
    check resolveConfig(env, false, useRouter = true).allowPython == false
    check resolveConfig(env, false, useRouter = true,
                        allowPython = true).allowPython == true

  test "system rule states Nim always and the approved exception":
    check "always use Nim" in nimAlwaysRule
    check "execute_python" in nimAlwaysRule
    check "--allow-python" in nimAlwaysRule

  test "default registry has no execute_python, native tools remain":
    let store = newMemoryStore(getTempDir() / "hermes_python_lock_test")
    let reg = newToolRegistry(store, "python", "python_worker/tool_runner.py",
                              yoloMode = true)
    reg.initDefaultTools()
    check reg.allowPython == false
    check not reg.tools.hasKey("execute_python")
    check reg.tools.hasKey("write_file")
    check reg.tools.hasKey("terminal")
    for schema in reg.getOpenAIToolsSchema():
      check schema{"function"}{"name"}.getStr("") != "execute_python"
    let blocked = reg.executeTool("execute_python", """{"code":"print(1)"}""")
    check "disabled" in blocked
    check "Nim" in blocked

  test "terminal cannot bypass the lock with the Python interpreter":
    let store = newMemoryStore(getTempDir() / "hermes_python_lock_test")
    let reg = newToolRegistry(store, "python", "python_worker/tool_runner.py",
                              yoloMode = true)
    reg.initDefaultTools()
    check "disabled" in reg.executeTool("terminal",
      """{"command":"python -c \"print(1)\""}""")
    check "disabled" in reg.executeTool("terminal",
      """{"command":"nim --version && python3 script.py"}""")
    check invokesPython("py -3 tool.py")
    check invokesPython("./script.py")
    check invokesPython("bash -c 'python3 -c pass'")
    check invokesPython("env python3.11 script.pyw")
    check invokesPython("FOO=1 pypy3 -c pass")
    check invokesPython("$(python3 --version)")
    check invokesPython("uv run python -c pass")
    check invokesPython("hermes --allow-python --eval-py pass")
    check invokesPython("hermes --allow''-python --eval-py pass")
    check invokesPython("pyt''hon3 -c pass")
    check invokesPython("ipython3 -c pass")
    check invokesPython("uvx ruff")
    check invokesPython("pip3.11 install x")
    check invokesPython("a=pyt; b=hon3; $a$b -c pass")
    check invokesPython("hermes --allow-$a$b pass")
    check not invokesPython("nim c -r tests/test_core.nim")
    check not invokesPython("git status")

  test "explicit exception registers execute_python":
    let store = newMemoryStore(getTempDir() / "hermes_python_lock_test")
    let reg = newToolRegistry(store, "python", "python_worker/tool_runner.py",
                              yoloMode = true, allowPython = true)
    reg.initDefaultTools()
    check reg.allowPython == true
    check reg.tools.hasKey("execute_python")
    var inSchema = false
    for schema in reg.getOpenAIToolsSchema():
      if schema{"function"}{"name"}.getStr("") == "execute_python":
        inSchema = true
    check inSchema
