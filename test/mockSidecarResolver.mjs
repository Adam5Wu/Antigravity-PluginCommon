const MOCK_SDK_URL = new URL('./mockSidecarSdk.mjs', import.meta.url).href;

export async function resolve(specifier, context, nextResolve) {
  if (specifier === 'sidecar_sdk') {
    return { shortCircuit: true, url: MOCK_SDK_URL };
  }
  return nextResolve(specifier, context);
}
