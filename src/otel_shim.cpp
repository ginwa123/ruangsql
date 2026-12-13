// C ABI around opentelemetry-cpp so the Zig package can trace without C++ interop.
#include "otel_shim.h"

#include <memory>
#include <utility>

#include <opentelemetry/sdk/resource/resource.h>
#include <opentelemetry/trace/provider.h>
#include <opentelemetry/trace/span.h>
#include <opentelemetry/trace/tracer.h>

#if __has_include(<opentelemetry/exporters/otlp/otlp_http_exporter_factory.h>) && \
    __has_include(<opentelemetry/sdk/trace/batch_span_processor_factory.h>)
#include <opentelemetry/exporters/otlp/otlp_http_exporter_factory.h>
#include <opentelemetry/exporters/otlp/otlp_http_exporter_options.h>
#include <opentelemetry/sdk/trace/batch_span_processor_factory.h>
#include <opentelemetry/sdk/trace/batch_span_processor_options.h>
#include <opentelemetry/sdk/trace/tracer_provider_factory.h>
#define RUANGSQL_HAVE_OTLP 1
#endif

namespace trace_api = opentelemetry::trace;
namespace resource_sdk = opentelemetry::sdk::resource;

static std::shared_ptr<trace_api::TracerProvider> g_provider;
static opentelemetry::nostd::shared_ptr<trace_api::Tracer> g_tracer;

struct span_handle {
    opentelemetry::nostd::shared_ptr<trace_api::Span> span;
};

extern "C" int ruangsql_otel_init(const char *service_name, const char *endpoint) {
#ifdef RUANGSQL_HAVE_OTLP
    namespace otlp = opentelemetry::exporter::otlp;
    namespace trace_sdk = opentelemetry::sdk::trace;
    otlp::OtlpHttpExporterOptions options;
    options.url = endpoint;
    auto exporter = otlp::OtlpHttpExporterFactory::Create(options);
    trace_sdk::BatchSpanProcessorOptions batch;
    auto processor = trace_sdk::BatchSpanProcessorFactory::Create(std::move(exporter), batch);
    resource_sdk::ResourceAttributes attributes{{"service.name", service_name}};
    auto resource = resource_sdk::Resource::Create(attributes);
    g_provider = trace_sdk::TracerProviderFactory::Create(std::move(processor), resource);
    g_tracer = g_provider->GetTracer(service_name);
    return g_tracer ? 0 : 1;
#else
    // No OTLP exporter in this opentelemetry-cpp build: tracing stays a no-op.
    (void)service_name;
    (void)endpoint;
    return 1;
#endif
}

extern "C" void ruangsql_otel_shutdown(void) {
    g_tracer = opentelemetry::nostd::shared_ptr<trace_api::Tracer>();
    g_provider.reset();
}

extern "C" void *ruangsql_otel_start_span(const char *name, int kind) {
    if (!g_tracer) return nullptr;
    trace_api::StartSpanOptions options;
    options.kind = static_cast<trace_api::SpanKind>(kind);
    auto span = g_tracer->StartSpan(name, options);
    return new span_handle{std::move(span)};
}

extern "C" void ruangsql_otel_set_str(void *span, const char *key, const char *value) {
    if (!span) return;
    static_cast<span_handle *>(span)->span->SetAttribute(key, value);
}

extern "C" void ruangsql_otel_record_error(void *span, const char *message) {
    if (!span) return;
    static_cast<span_handle *>(span)->span->SetStatus(trace_api::StatusCode::kError, message);
}

extern "C" void ruangsql_otel_end_span(void *span) {
    if (!span) return;
    auto *handle = static_cast<span_handle *>(span);
    handle->span->End();
    delete handle;
}
