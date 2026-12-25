/* A C frame between a C++ caller and a C++ callback that throws. -fexceptions gives it
   the unwind table entry that the exception needs to pass through it. */
int c_frame(void (*callback)(int *), int *value)
{
    int local = *value;
    callback(&local);
    return local + 1;
}
