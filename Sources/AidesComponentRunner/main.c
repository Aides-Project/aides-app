// One invocation, one engine. No std/os module, native extensions, bytecode
// loader or I/O functions. Only the broker can act on requests from this pipe.
#include <quickjs.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>

#define FRAME 1048576
static char frame[FRAME + 2];
static int requests;

static JSValue receive(JSContext *ctx) {
    if (!fgets(frame, sizeof(frame), stdin)) _Exit(70);
    size_t size = strlen(frame);
    if (!size || frame[size - 1] != '\n') _Exit(70);
    // JSON frames, including untrusted provider objects, can never start
    // with '!'. The broker alone emits a bounded, non-secret failure code.
    if (frame[0] == '!') {
        if (size < 3 || size > 32) _Exit(70);
        JSValue error = JS_NewError(ctx);
        if (JS_IsException(error)) _Exit(70);
        JS_DefinePropertyValueStr(ctx, error, "code", JS_NewStringLen(ctx, frame + 1, size - 2), JS_PROP_ENUMERABLE);
        return JS_Throw(ctx, error);
    }
    return JS_ParseJSON(ctx, frame, size, "<input>");
}

static void send_frame(JSContext *ctx, char kind, JSValueConst value) {
    JSValue json = JS_JSONStringify(ctx, value, JS_UNDEFINED, JS_UNDEFINED);
    if (!JS_IsString(json)) _Exit(65);
    size_t size;
    const char *data = JS_ToCStringLen(ctx, &size, json);
    if (!data || size >= FRAME || memchr(data, '\n', size)) _Exit(75);
    if (putchar(kind) == EOF || fwrite(data, 1, size, stdout) != size ||
        putchar('\n') == EOF || fflush(stdout)) _Exit(70);
    JS_FreeCString(ctx, data);
    JS_FreeValue(ctx, json);
}

static JSValue invoke(JSContext *ctx, JSValueConst self, int argc, JSValueConst *argv) {
    if (argc != 1 || ++requests > 8) _Exit(75);
    send_frame(ctx, '?', argv[0]);
    return receive(ctx);
}

static void limit(int resource, rlim_t size) {
    struct rlimit r = { size, size };
    if (setrlimit(resource, &r)) _Exit(69);
}

int main(void) {
    limit(RLIMIT_CORE, 0);
    limit(RLIMIT_CPU, 3);
    limit(RLIMIT_NOFILE, 16);
    JSRuntime *rt = JS_NewRuntime();
    if (!rt) return 69;
    JS_SetMemoryLimit(rt, 32 << 20);
    JS_SetMaxStackSize(rt, 512 << 10);
    JSContext *ctx = JS_NewContext(rt);
    if (!ctx) return 69;
    JSValue payload = receive(ctx);
    JSValue source = JS_GetPropertyStr(ctx, payload, "source");
    if (!JS_IsString(source)) return 65;
    size_t size;
    const char *text = JS_ToCStringLen(ctx, &size, source);
    if (!text || size > (512 << 10)) return 65;
    JSValue global = JS_GetGlobalObject(ctx);
    JS_SetPropertyStr(ctx, global, "__broker", JS_NewCFunction(ctx, invoke, "broker", 1));
    JS_SetPropertyStr(ctx, global, "__request", JS_DupValue(ctx, payload));
    static const char setup[] =
        "'use strict'; const __sdk = ((broker,request) => {"
        " const read = (id,input={}) => broker({id,input});"
        " return {config: request.config, resources: request.resources, context: Object.freeze(request.context || {}),"
        " operations: {read}, storage: {query:read},"
        " proposals: {create:(collection,records,revision)=>({collection,records,revision})},"
        " runtime: {version:1}, log:()=>{}};"
        "})(__broker,__request);";
    JSValue setup_result = JS_Eval(ctx, setup, sizeof(setup)-1, "<sdk>", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(setup_result)) return 69;
    JS_FreeValue(ctx, setup_result);
    JSValue loaded = JS_Eval(ctx, text, size, "<component>", JS_EVAL_TYPE_GLOBAL | JS_EVAL_FLAG_STRICT);
    if (JS_IsException(loaded)) return 65;
    JS_FreeValue(ctx, loaded);
    static const char call[] = "main(__request.input, __sdk)";
    JSValue result = JS_Eval(ctx, call, sizeof(call)-1, "<operation>", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(result)) return 65;
    send_frame(ctx, '=', result);
    JS_FreeValue(ctx, result);
    JS_FreeCString(ctx, text);
    JS_FreeValue(ctx, source);
    JS_FreeValue(ctx, payload);
    JS_FreeValue(ctx, global);
    JS_FreeContext(ctx);
    JS_FreeRuntime(rt);
    return 0;
}
