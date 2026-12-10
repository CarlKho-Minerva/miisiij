import { describe, expect, it } from "vitest";
import { AVATAR_COLORS, AvatarColors, type KeyValue } from "./avatarColors";

function memory(): KeyValue & { data: Map<string, string> } {
  const data = new Map<string, string>();
  return { data, getItem: (k) => data.get(k) ?? null, setItem: (k, v) => void data.set(k, v) };
}

const ids = (n: number, prefix = "user") => Array.from({ length: n }, (_, i) => `${prefix}-${i}-0f3a9c`);

describe("avatar colours in order of first sight", () => {
  it("gives the first five people terracotta, dusty blue, sage, clay rose and ochre", () => {
    const a = new AvatarColors(memory());
    expect(ids(5).map((id) => a.color(id))).toEqual(["#B5654A", "#6C8296", "#7D8B6A", "#B87A78", "#B0823A"]);
  });

  it("gives twelve people twelve different colours", () => {
    const a = new AvatarColors(memory());
    const colours = ids(12).map((id) => a.color(id));
    expect(new Set(colours).size).toBe(12);
    expect(colours).toEqual([...AVATAR_COLORS]);
  });

  it("keeps each colour after a reload", () => {
    const kv = memory();
    const first = new AvatarColors(kv);
    const before = ids(7).map((id) => first.color(id));
    const again = new AvatarColors(kv);
    // Asked in a different order, the answers stay the same.
    const after = ids(7).reverse().map((id) => again.color(id)).reverse();
    expect(after).toEqual(before);
  });

  it("never changes anyone's colour when new people appear", () => {
    const kv = memory();
    const a = new AvatarColors(kv);
    const before = ids(4).map((id) => a.color(id));
    ids(20, "newcomer").forEach((id) => a.color(id));
    expect(ids(4).map((id) => a.color(id))).toEqual(before);
    expect(ids(4).map((id) => new AvatarColors(kv).color(id))).toEqual(before);
  });

  it("gives a newcomer the least-used colour, earliest in the order when tied", () => {
    const a = new AvatarColors(memory());
    ids(13).forEach((id) => a.color(id)); // 13th wraps to terracotta
    expect(a.color("late-arrival")).toBe(AVATAR_COLORS[1]);
  });

  it("never writes a user id to storage", () => {
    const kv = memory();
    const a = new AvatarColors(kv);
    ids(3).forEach((id) => a.color(id));
    const stored = [...kv.data.values()].join("");
    for (const id of ids(3)) expect(stored).not.toContain(id);
  });

  it("starts a fresh list when storage holds something unreadable", () => {
    const kv = memory();
    kv.setItem("miisiij.avatars.v1", "{not json");
    expect(new AvatarColors(kv).color("x")).toBe(AVATAR_COLORS[0]);
  });
});
