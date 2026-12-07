import readline from "node:readline";

const send = (message) => process.stdout.write(JSON.stringify(message) + "\n");

const input = readline.createInterface({ input: process.stdin });

input.on("line", (line) => {
  if (!line.trim()) return;
  const request = JSON.parse(line);
  if (String(request.code).includes("throw")) {
    send({ id: request.id, status: "error", message: "boom" });
  } else if (String(request.code).includes("slow")) {
    // Deliberately do not answer, to test the client-side timeout.
  } else {
    process.stdout.write("mock-out\n");
    send({
      id: request.id,
      status: "done",
      result: `mock:${request.ns || "user"}:${request.code}`,
    });
  }
});
