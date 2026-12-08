// Loaded before the app (node --require ./tracing.js): the instrumentations patch http,
// express, fetch and pino as they are required, so they must be registered first.
// Exporters, endpoint, service name and intervals come from the OTEL_* environment.
const { NodeSDK } = require('@opentelemetry/sdk-node');
const { HttpInstrumentation } = require('@opentelemetry/instrumentation-http');
const { ExpressInstrumentation } = require('@opentelemetry/instrumentation-express');
const { UndiciInstrumentation } = require('@opentelemetry/instrumentation-undici');
const { PinoInstrumentation } = require('@opentelemetry/instrumentation-pino');

const sdk = new NodeSDK({
  instrumentations: [
    // Probes every 5 s are noise, not traffic.
    new HttpInstrumentation({ ignoreIncomingRequestHook: (req) => req.url === '/healthz' }),
    new ExpressInstrumentation(),
    // Node's global fetch() is undici, not the http module: without this the outgoing call
    // has no span and, worse, no traceparent header, so the trace stops at this service.
    new UndiciInstrumentation(),
    // Adds trace_id/span_id to every log line and sends the records over OTLP too.
    new PinoInstrumentation(),
  ],
});
sdk.start();

// Flush what is buffered before the pod goes away.
process.once('SIGTERM', () => {
  sdk.shutdown().finally(() => process.exit(0));
});
