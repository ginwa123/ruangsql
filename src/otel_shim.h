#ifndef RUANGSQL_OTEL_SHIM_H
#define RUANGSQL_OTEL_SHIM_H

#ifdef __cplusplus
extern "C" {
#endif

int ruangsql_otel_init(const char *service_name, const char *endpoint);
void ruangsql_otel_shutdown(void);
void *ruangsql_otel_start_span(const char *name, int kind);
void ruangsql_otel_set_str(void *span, const char *key, const char *value);
void ruangsql_otel_record_error(void *span, const char *message);
void ruangsql_otel_end_span(void *span);

#ifdef __cplusplus
}
#endif

#endif
