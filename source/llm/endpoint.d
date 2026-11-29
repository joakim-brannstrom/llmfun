// Endpoint specific functionality
module llm.endpoint;

import llm.config : EndpointType, toRequestConfig;
import llm.query : LlmSlotRequester;

long getContextSize(T)(T conf) {
    final switch (conf.server.toType) with (EndpointType) {
    case unknown:
    case openAiv1:
        return conf.contextSize;
    case llamaCpp:
        import std.array : empty;

        if (conf.server.slotUrl.empty)
            return conf.contextSize;

        auto slot = LlmSlotRequester(conf.toRequestConfig);
        return slot.request(conf.contextSize);
    case deepseek:
        return conf.contextSize;
    }
}
