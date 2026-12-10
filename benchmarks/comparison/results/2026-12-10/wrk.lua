done = function(summary, latency, requests)
  io.write(string.format("P99_MS: %.3f\n", latency:percentile(99) / 1000))
  io.write(string.format("MEAN_MS: %.3f\n", latency.mean / 1000))
end
