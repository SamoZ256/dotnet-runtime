/* Usage: tls_main PATH-OF-LIBTLS_DL.SO

   Each thread finds the initial values, sets every variable to its own values, waits
   until all threads have done so and checks that its values are unchanged. exe_le is
   local-exec; the executable reaches lib_gd directly with initial-exec. */
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>

#define THREADS 4

extern __thread int lib_gd;
int lib_get_gd(void);
void lib_set_gd(int value);
int lib_get_ie(void);
void lib_set_ie(int value);

static __thread int exe_le = 1;
static int (*dl_get)(void);
static void (*dl_set)(int);
static pthread_barrier_t barrier;

static int initial(void) { return exe_le == 1 && lib_gd == 5 && lib_get_gd() == 5 && lib_get_ie() == 7 && dl_get() == 85; }

static void *run(void *arg)
{
    int id = (int)(intptr_t)arg;
    int ok = initial();
    exe_le = 100 + id;
    lib_set_gd(200 + id);
    lib_set_ie(300 + id);
    dl_set(400 + id);
    pthread_barrier_wait(&barrier);
    ok = ok && exe_le == 100 + id && lib_gd == 200 + id && lib_get_ie() == 300 + id && dl_get() == 400 + id;
    lib_gd = 500 + id;
    ok = ok && lib_get_gd() == 500 + id;
    return (void *)(intptr_t)ok;
}

int main(int argc, char **argv)
{
    pthread_t threads[THREADS];
    void *dl, *result;
    int i, passed = 0;

    if (argc != 2)
        return 2;
    dl = dlopen(argv[1], RTLD_NOW);
    if (dl == NULL) {
        fprintf(stderr, "%s\n", dlerror());
        return 1;
    }
    dl_get = (int (*)(void))dlsym(dl, "dl_get");
    dl_set = (void (*)(int))dlsym(dl, "dl_set");
    if (dl_get == NULL || dl_set == NULL)
        return 1;
    pthread_barrier_init(&barrier, NULL, THREADS);
    for (i = 0; i < THREADS; i++)
        if (pthread_create(&threads[i], NULL, run, (void *)(intptr_t)i) != 0)
            return 1;
    for (i = 0; i < THREADS; i++) {
        pthread_join(threads[i], &result);
        passed += (int)(intptr_t)result;
    }
    printf("TLS threads=%d main=%d\n", passed, initial());
    return passed == THREADS && initial() ? 0 : 1;
}
