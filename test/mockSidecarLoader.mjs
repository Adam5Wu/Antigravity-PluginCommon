import { register } from 'node:module';

register(new URL('./mockSidecarResolver.mjs', import.meta.url));
