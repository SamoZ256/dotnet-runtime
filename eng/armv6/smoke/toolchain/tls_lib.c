/* Thread-local variables of a library loaded at startup. -fPIC makes lib_gd
   general-dynamic; lib_ie asks for initial-exec. */
__thread int lib_gd = 5;
__attribute__((tls_model("initial-exec"))) __thread int lib_ie = 7;

int lib_get_gd(void) { return lib_gd; }
void lib_set_gd(int value) { lib_gd = value; }
int lib_get_ie(void) { return lib_ie; }
void lib_set_ie(int value) { lib_ie = value; }
