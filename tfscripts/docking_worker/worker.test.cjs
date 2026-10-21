const test = require("node:test");
const assert = require("node:assert/strict");
const worker = require("./DockingDispatch/index.js");

test("queue worker uses its identity for the selected lab VM and returns a result", async () => {
  const previous = global.fetch;
  const keys = ["IDENTITY_ENDPOINT", "IDENTITY_HEADER", "ARM_SUBSCRIPTION_ID", "ARM_RESOURCE_GROUP"];
  const oldEnv = Object.fromEntries(keys.map(key => [key, process.env[key]]));
  const calls = [];
  try {
    process.env.IDENTITY_ENDPOINT = "http://identity.local/token";
    process.env.IDENTITY_HEADER = "worker-header";
    process.env.ARM_SUBSCRIPTION_ID = "sub-id";
    process.env.ARM_RESOURCE_GROUP = "lab-rg";
    global.fetch = async (url, options) => {
      calls.push({ url: String(url), options });
      if (String(url).startsWith("http://identity.local")) {
        return new Response(JSON.stringify({ access_token: "arm-token" }), { status: 200 });
      }
      return new Response(JSON.stringify({ value: [{ message: "relay online" }] }), { status: 200 });
    };
    const context = { bindings: {}, log: () => {} };
    await worker(context, { id: "job-1", targetVm: "Scopuli", probeTarget: "relay.internal" });
    const arm = calls.find(call => call.options.method === "POST");
    assert.match(arm.url, /virtualMachines\/Scopuli\/runCommand/);
    assert.equal(arm.options.headers.Authorization, "Bearer arm-token");
    assert.equal(JSON.parse(arm.options.body).script[0], "getent hosts relay.internal");
    assert.equal(JSON.parse(context.bindings.result).status, "completed");
  } finally {
    global.fetch = previous;
    for (const key of keys) {
      if (oldEnv[key] === undefined) delete process.env[key];
      else process.env[key] = oldEnv[key];
    }
  }
});

test("worker refuses VM names outside the two lab targets", async () => {
  const context = { bindings: {}, log: () => {} };
  await worker(context, { id: "job-2", targetVm: "OtherVM", probeTarget: "relay.internal" });
  assert.equal(JSON.parse(context.bindings.result).status, "failed");
});

test("worker polls ARM when Run Command is accepted asynchronously", async () => {
  const previous = global.fetch;
  const keys = ["IDENTITY_ENDPOINT", "IDENTITY_HEADER", "ARM_SUBSCRIPTION_ID", "ARM_RESOURCE_GROUP"];
  const oldEnv = Object.fromEntries(keys.map(key => [key, process.env[key]]));
  let polls = 0;
  try {
    process.env.IDENTITY_ENDPOINT = "http://identity.local/token";
    process.env.IDENTITY_HEADER = "worker-header";
    process.env.ARM_SUBSCRIPTION_ID = "sub-id";
    process.env.ARM_RESOURCE_GROUP = "lab-rg";
    global.fetch = async (url, options) => {
      if (String(url).startsWith("http://identity.local")) {
        return new Response(JSON.stringify({ access_token: "arm-token" }), { status: 200 });
      }
      if (options.method === "POST") {
        return new Response("", { status: 202, headers: { Location: "https://management.azure.com/operations/123" } });
      }
      polls++;
      return new Response(JSON.stringify({ value: [{ message: "delayed result" }] }), { status: 200 });
    };
    const context = { bindings: {}, log: () => {} };
    await worker(context, { id: "job-3", targetVm: "Rocinante", probeTarget: "localhost" });
    assert.equal(polls, 1);
    assert.match(JSON.parse(context.bindings.result).output, /delayed result/);
  } finally {
    global.fetch = previous;
    for (const key of keys) {
      if (oldEnv[key] === undefined) delete process.env[key];
      else process.env[key] = oldEnv[key];
    }
  }
});
