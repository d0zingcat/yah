/** Durable Object holding one counter. Instances are named per device-day, global-day, or registration-day. */
export class UsageCounter {
  constructor(private readonly state: DurableObjectState) {}

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const used = (await this.state.storage.get<number>("used")) ?? 0;
    if (url.pathname === "/add" && request.method === "POST") {
      const { amount } = (await request.json()) as { amount: number };
      const next = used + Math.max(0, Math.floor(amount));
      await this.state.storage.put("used", next);
      if ((await this.state.storage.getAlarm()) === null) {
        await this.state.storage.setAlarm(Date.now() + 3 * 24 * 60 * 60 * 1000);
      }
      return Response.json({ used: next });
    }
    return Response.json({ used });
  }

  async alarm(): Promise<void> {
    await this.state.storage.deleteAll();
  }
}

export async function readUsed(ns: DurableObjectNamespace, name: string): Promise<number> {
  const res = await ns.get(ns.idFromName(name)).fetch("https://usage/get");
  return ((await res.json()) as { used: number }).used;
}

export async function addUsed(ns: DurableObjectNamespace, name: string, amount: number): Promise<number> {
  const res = await ns.get(ns.idFromName(name)).fetch("https://usage/add", {
    method: "POST",
    body: JSON.stringify({ amount }),
  });
  return ((await res.json()) as { used: number }).used;
}
