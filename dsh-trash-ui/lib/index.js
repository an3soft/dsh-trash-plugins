// Host half of dsh-trash-ui: intentionally empty.
//
// The package exists so the Host Loader has an enabled row whose package
// declares `dsh.client`; `dsh-client-modules` then composes the browser bundle
// from ./client into the boot graph. The row itself provides no Host service.

export const name = "dsh-trash-ui";

export function apply() {
  // no host behavior
}