module llm.local;

import core.sync : Mutex;
import std.algorithm : map;
import std.sumtype : match;
import logger = std.logger;

import llm.common.config : EmbedConfig, LocalEmbedConfig, RemoteEmbedConfig;
import llm.common.embedder : Embedder, registerEmbedderFactory;
import llm.llama.model : Model;

private:

shared Mutex createEmbedder;

shared Mutex modelIndex;
shared Model[string] models;

Model getModel(string name) nothrow {
    modelIndex.lock_nothrow();
    scope (exit)
        modelIndex.unlock_nothrow();

    if (auto m = name in models) {
        return cast()*m;
    }
    return null;
}

void addModel(string name, Model model) nothrow {
    modelIndex.lock_nothrow();
    scope (exit)
        modelIndex.unlock_nothrow();

    models[name] = cast(shared) model;
}

extern (C) void initLlmfunLocalModel() {
    llamaInit();
    registerEmbedderFactory("local", &createLocalEmbedder);
}

extern (C) void deinitLlmfunLocalModel() {
    llamaDeinit();
}

string localModelCacheKey(LocalEmbedConfig local) {
    import std.conv : text;

    return text(local.modelName, "\0", local.modelPath.toString, "\0",
            local.chunkSize, "\0", local.nBatch, "\0", local.uBatch, "\0",
            local.cpuThreads, "\0", local.cpuThreadsBatch, "\0", cast(int) local.mode);
}

Embedder constructLlamaEmbedder(LocalEmbedConfig local, Model context, int smallTokenSize = 0) {
    import llm.local.llama_embedder : LlamaEmbedder;

    scope (failure)
        context.destroy();
    return new LlamaEmbedder(local, context, destroyModel: true, smallTokenSize: smallTokenSize);
}

Embedder createLocalEmbedder(EmbedConfig config) {
    return config.match!((RemoteEmbedConfig _) => null, // not our type
            (LocalEmbedConfig local) {
        import llm.llama.model : LlamaParams, contextEmbedding, applyMode;

        createEmbedder.lock_nothrow();
        scope (exit)
            createEmbedder.unlock_nothrow();

        const cacheKey = localModelCacheKey(local);
        auto base = getModel(cacheKey);
        if (base is null) {
            auto params = contextEmbedding(LlamaParams.make(), ctxSize: cast(uint) local.chunkSize,
                nBatch: cast(uint) local.nBatch,
                uBatch: cast(uint) local.uBatch, threads: cast(int) local.cpuThreads,
                threadsBatch: cast(int) local.cpuThreadsBatch);
            params = params.applyMode(local.mode);
            base = new Model(local.modelPath, params);
            addModel(cacheKey, base);
        }

        return constructLlamaEmbedder(local, new Model(base));
    });
}

void llamaInit() nothrow {
    import llm.llama.llama_import : llama_backend_init, llama_log_set, ggml_log_level;

    createEmbedder = cast(shared) new Mutex;
    modelIndex = cast(shared) new Mutex;

    static struct LlamaLog {
        string buf;
    }

    static LlamaLog userData;

    extern (C) static void llamaLog(ggml_log_level level, const char* rawStr, void* userData) {
        import std.array : empty;
        import std.string : fromStringz, strip;

        auto data = cast(LlamaLog*) userData;
        auto str = fromStringz(rawStr);

        if (!data.buf.empty) {
            str = data.buf ~ str;
            data.buf = null;
        }
        str = str.strip;

        final switch (level) {
        case ggml_log_level.GGML_LOG_LEVEL_NONE:
            logger.tracef("[%s]: %s", level, str);
            break;
        case ggml_log_level.GGML_LOG_LEVEL_DEBUG:
            logger.tracef("[%s]: %s", level, str);
            break;
        case ggml_log_level.GGML_LOG_LEVEL_INFO:
            logger.tracef("[%s]: %s", level, str);
            break;
        case ggml_log_level.GGML_LOG_LEVEL_WARN:
            logger.tracef("[%s]: %s", level, str);
            break;
        case ggml_log_level.GGML_LOG_LEVEL_ERROR:
            logger.error(str);
            break;
        case ggml_log_level.GGML_LOG_LEVEL_CONT:
            data.buf ~= str;
            break;
        }
    }

    try {
        llama_backend_init();
        llama_log_set(&llamaLog, &userData);
    } catch (Exception e) {
        try {
            logger.warningf("Unable to initialize llama backend: %s", e.msg);
        } catch (Exception e) {
        }
    }
}

void llamaDeinit() nothrow {
    import llm.llama.llama_import : llama_backend_free;

    modelIndex.lock_nothrow();
    scope (exit)
        modelIndex.unlock_nothrow();

    try {
        foreach (m; (cast() models).byValue.map!(a => cast() a)) {
            try {
                m.destroy;
            } catch (Exception e) {
            }
        }
        llama_backend_free();
    } catch (Exception e) {
        try {
            logger.warningf("Unable to deinit llama backedn: %s", e.msg);
        } catch (Exception e) {
        }
    }
    models = null;
}

version (unittest) {
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;
    import core.thread : Thread;
    import std.algorithm : canFind;
    import std.exception : collectException;
    import std.process : environment;

    import llm.common.embedder : EmbedError;

    private final class LocalEmbedPairGate {
        private Mutex mutex;
        private Condition changed;
        private size_t arrivals;
        private bool released;

        this() {
            mutex = new Mutex;
            changed = new Condition(mutex);
        }

        void awaitPair() {
            synchronized (mutex) {
                ++arrivals;
                if (arrivals == 2) {
                    released = true;
                    changed.notifyAll();
                }
            }
            synchronized (mutex) {
                while (!released)
                    changed.wait();
            }
        }
    }

    private float[] embedded(Embedder owner, string text) {
        return owner.embedQuery(text).match!((float[] values) {
            assert(values.length > 0);
            return values.dup;
        }, (EmbedError error) {
            assert(false, error.errorMsg);
            return float[].init;
        });
    }
}
