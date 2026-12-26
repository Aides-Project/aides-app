// Single-use, sandboxed QuickJS evaluation. No component APIs or native host functions.
#include <quickjs.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <sandbox.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define INPUT_LIMIT (3 << 20)
#define SOURCE_LIMIT (512 << 10)
#define OUTPUT_LIMIT (1 << 20)
#define PREFIX "(function(input,state,event){'use strict';\n"
#define SUFFIX "\n})"

static char frame[INPUT_LIMIT + 1];
static char program[sizeof(PREFIX) + SOURCE_LIMIT + sizeof(SUFFIX)];
static uint64_t deadline;

static int interrupt(JSRuntime *rt, void *opaque) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) >= deadline;
}

static void limit(int resource, rlim_t amount) {
    struct rlimit r = {amount, amount};
    if (setrlimit(resource, &r)) _Exit(69);
}

// The parent spawns suspended, with an empty environment, cwd / and only
// private stdio. No script or user input passes through until confinement
// succeeds. Refuse to run if this OS lacks the required sandbox semantics.
static void isolate(void) {
    limit(RLIMIT_CORE, 0);
    limit(RLIMIT_CPU, 3);
    limit(RLIMIT_NOFILE, 16);
    limit(RLIMIT_FSIZE, 0);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    char *error = NULL;
    if (sandbox_init("(version 1)(deny default (with no-log))", 0, &error)) _Exit(69);
#pragma clang diagnostic pop
    if (open("/", O_RDONLY) >= 0 || errno != EPERM) _Exit(69);
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd >= 0) {
        struct sockaddr_in address = {
            .sin_len = sizeof(address), .sin_family = AF_INET,
            .sin_addr = { htonl(INADDR_LOOPBACK) }
        };
        if (bind(fd, (struct sockaddr *)&address, sizeof(address)) >= 0 || errno != EPERM) _Exit(69);
        close(fd);
    } else if (errno != EPERM) _Exit(69);
}

static void evaluate(const char *data, size_t count, int test) {
    JSRuntime *rt = JS_NewRuntime();
    if (!rt) _Exit(69);
    JS_SetMemoryLimit(rt, 32 << 20);
    JS_SetMaxStackSize(rt, 512 << 10);
    JS_SetCanBlock(rt, 0);
    JSContext *ctx = JS_NewContext(rt);
    if (!ctx) _Exit(69);
    JSValue payload = JS_ParseJSON(ctx, data, count, "<input>");
    if (!JS_IsObject(payload)) _Exit(65);
    JSValue source = JS_GetPropertyStr(ctx, payload, "script");
    if (!JS_IsString(source)) _Exit(65);
    size_t size;
    const char *text = JS_ToCStringLen(ctx, &size, source);
    if (!text || !size || size > SOURCE_LIMIT || memchr(text, 0, size)) _Exit(65);
    memcpy(program, PREFIX, sizeof(PREFIX) - 1);
    memcpy(program + sizeof(PREFIX) - 1, text, size);
    memcpy(program + sizeof(PREFIX) - 1 + size, SUFFIX, sizeof(SUFFIX));

    JSValue args[] = {
        JS_GetPropertyStr(ctx, payload, "input"),
        JS_GetPropertyStr(ctx, payload, "state"),
        JS_GetPropertyStr(ctx, payload, "event")
    };
    if (JS_IsUndefined(args[2])) args[2] = JS_NULL;
    if (!JS_IsObject(args[0]) || !JS_IsObject(args[1]) ||
        (!JS_IsNull(args[2]) && !JS_IsObject(args[2]))) _Exit(65);
    deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) +
        (JS_IsNull(args[2]) ? 3000000000ULL : 500000000ULL);
    JS_SetInterruptHandler(rt, interrupt, NULL);
    JSValue function = JS_Eval(ctx, program, strlen(program), "<canvas>", JS_EVAL_TYPE_GLOBAL | JS_EVAL_FLAG_STRICT);
    if (!JS_IsFunction(ctx, function)) _Exit(65);
    JSValue result = JS_Call(ctx, function, JS_UNDEFINED, 3, args);
    if (!JS_IsObject(result)) _Exit(65);
    JSValue json = JS_JSONStringify(ctx, result, JS_UNDEFINED, JS_UNDEFINED);
    if (!JS_IsString(json)) _Exit(65);
    const char *output = JS_ToCStringLen(ctx, &size, json);
    if (!output || !size || size > OUTPUT_LIMIT || memchr(output, '\n', size)) _Exit(75);
    if (test) {
        if (strcmp(output, "{\"state\":{\"x\":42}}")) _Exit(65);
        puts("OK");
    } else if (fwrite(output, 1, size, stdout) != size) _Exit(70);
    if (fflush(stdout)) _Exit(70);
    // Don't run finalizers. The entire address space is discarded on exit.
    _Exit(0);
}

int main(int argc, char **argv) {
    isolate();
    if (argc == 2 && !strcmp(argv[1], "--self-test")) {
        static const char test[] =
            "{\"input\":{\"n\":21},\"state\":{},\"script\":\""
            "if (event !== null || ['__broker','__sdk','process','require','fetch','std','os','WebSocket']"
            ".some(k=>k in globalThis)) throw 1; state.x=input.n*2; return {state};\"}";
        evaluate(test, sizeof(test) - 1, 1);
    }
    if (argc != 1 || write(STDOUT_FILENO, "!", 1) != 1) return 69;
    size_t count = fread(frame, 1, sizeof(frame), stdin);
    if (!feof(stdin) || !count || count > INPUT_LIMIT || ferror(stdin)) return 75;
    evaluate(frame, count, 0);
}
