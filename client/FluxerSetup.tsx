import { useCurrentUser } from "./guards";
import { useConfigStore } from "./configStore";

// Fluxer setup page: the instance URL and the sign-in identity. A user's
// Fluxer account has the same username as their kunguru account, and the
// shared kunguru password (kept in sync by the platform).
export default function FluxerSetup() {
  const user = useCurrentUser();
  const config = useConfigStore((s) => s.config);
  if (!user) return null;

  const domain = config?.fluxerDomain ?? "";

  if (config && !domain) {
    return (
      <div className="mx-auto max-w-2xl">
        <h1 className="mb-2 text-2xl font-semibold tracking-tight">Setting up Fluxer</h1>
        <p className="text-sm text-neutral-500">
          Fluxer is not configured for this deployment.
        </p>
      </div>
    );
  }

  const url = domain ? `https://${domain}` : "";
  return (
    <div className="mx-auto max-w-2xl">
      <h1 className="mb-2 text-2xl font-semibold tracking-tight">Setting up Fluxer</h1>
      <p className="mb-6 text-sm text-neutral-500">
        Fluxer is the chat platform your account lives on. Sign in with your
        kunguru username and password.
      </p>
      <div className="space-y-3 text-sm">
        <div>
          <div className="text-neutral-500">Server</div>
          <a className="font-mono underline" href={url} target="_blank" rel="noreferrer">
            {url}
          </a>
        </div>
        <div>
          <div className="text-neutral-500">Your username</div>
          <div className="font-mono">{user.username}</div>
        </div>
        <div>
          <div className="text-neutral-500">Password</div>
          <div>Your kunguru password (the same one you use here)</div>
        </div>
      </div>
    </div>
  );
}
