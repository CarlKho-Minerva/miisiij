// Optional extensions. Deleting this folder and building with
// MIISIIJ_NO_EXTENSIONS=1 leaves the app working without them.
import type { Extension } from "../extensionApi";
import { summarise } from "./summarise";

export const extensions: Extension[] = [summarise];
