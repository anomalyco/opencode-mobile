/* SHΞN python executable (MIT, original code).
 * python.org's Android embeddable package ships libpython3.14.so but no
 * interpreter executable (embedding is the supported use). The agent needs
 * a real `python3` command, so this tiny PIE main links libpython and runs
 * the standard Py_BytesMain. Shipped as libpythonbin.so in jniLibs with
 * RUNPATH $ORIGIN so it finds libpython3.14.so in nativeLibraryDir.
 * PYTHONHOME (extracted stdlib) is set by the launcher/host. */
#include <Python.h>

int main(int argc, char **argv) { return Py_BytesMain(argc, argv); }
