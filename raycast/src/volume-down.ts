import { runControl } from "./shared";

export default async function Command() {
  await runControl("volumeDown");
}
