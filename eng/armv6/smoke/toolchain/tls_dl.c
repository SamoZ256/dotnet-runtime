/* A general-dynamic thread-local variable of a library loaded with dlopen. */
__thread int dl_gd = 85;

int dl_get(void) { return dl_gd; }
void dl_set(int value) { dl_gd = value; }
