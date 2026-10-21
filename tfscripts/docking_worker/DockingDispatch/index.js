const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const allowedVms = new Set(["Rocinante", "Scopuli"]);

async function armToken() {
  if (!process.env.IDENTITY_ENDPOINT || !process.env.IDENTITY_HEADER) {
    throw new Error("Worker managed identity is unavailable");
  }
  const endpoint = new URL(process.env.IDENTITY_ENDPOINT);
  endpoint.searchParams.set("resource", "https://management.azure.com/");
  endpoint.searchParams.set("api-version", "2019-08-01");
  const response = await fetch(endpoint, {
    headers: { "X-IDENTITY-HEADER": process.env.IDENTITY_HEADER },
    signal: AbortSignal.timeout(10_000),
  });
  if (!response.ok) throw new Error(`Worker identity request failed (${response.status})`);
  const body = await response.json();
  if (!body.access_token) throw new Error("Worker identity response had no token");
  return body.access_token;
}

async function runDiagnostic(job) {
  const vm = job.targetVm || "Rocinante";
  if (!allowedVms.has(vm)) throw new Error("Unknown operations node");
  if (typeof job.probeTarget !== "string" || !job.probeTarget || job.probeTarget.length > 160) {
    throw new Error("Invalid telemetry host");
  }

  const token = await armToken();
  const subscription = process.env.ARM_SUBSCRIPTION_ID;
  const group = process.env.ARM_RESOURCE_GROUP;
  if (!subscription || !group) throw new Error("Worker ARM target is not configured");
  const url = `https://management.azure.com/subscriptions/${encodeURIComponent(subscription)}/resourceGroups/${encodeURIComponent(group)}/providers/Microsoft.Compute/virtualMachines/${encodeURIComponent(vm)}/runCommand?api-version=2024-11-01`;

  // Intentionally trusts the queue's targetVm and interpolates probeTarget
  // into a shell script. Both boundaries are part of this isolated CTF path.
  const script = `getent hosts ${job.probeTarget}`;
  let response = await fetch(url, {
    method: "POST",
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
    body: JSON.stringify({ commandId: "RunShellScript", script: [script] }),
    signal: AbortSignal.timeout(30_000),
  });
  if (!response.ok) throw new Error(`Run Command rejected the diagnostic (${response.status}): ${(await response.text()).slice(0, 500)}`);

  if (response.status === 202) {
    const location = response.headers.get("Location");
    if (!location || new URL(location).hostname !== "management.azure.com") {
      throw new Error("Run Command did not return an ARM result location");
    }
    for (let attempt = 0; attempt < 75; attempt++) {
      await sleep(2000);
      response = await fetch(location, {
        headers: { Authorization: `Bearer ${token}` },
        signal: AbortSignal.timeout(20_000),
      });
      if (response.status !== 202) break;
    }
    if (response.status === 202) throw new Error("Run Command timed out waiting for a result");
    if (!response.ok) throw new Error(`Run Command result failed (${response.status}): ${(await response.text()).slice(0, 500)}`);
  }

  const body = await response.json();
  const output = Array.isArray(body.value)
    ? body.value.map(item => item.message || "").join("\n")
    : JSON.stringify(body);
  return output.slice(0, 8000) || "Diagnostic completed without output.";
}

module.exports = async function (context, input) {
  const job = typeof input === "string" ? JSON.parse(input) : input;
  if (!job || typeof job.id !== "string") throw new Error("Malformed docking job");
  let result;
  try {
    const output = await runDiagnostic(job);
    result = { id: job.id, status: "completed", output, completedAt: new Date().toISOString() };
  } catch (error) {
    context.log(`Docking dispatch ${job.id} failed: ${error.message}`);
    result = { id: job.id, status: "failed", output: error.message, completedAt: new Date().toISOString() };
  }
  context.bindings.result = JSON.stringify(result);
};
