import { describe, it, expect } from 'vitest';
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.resolve(__dirname, '../..');

function readRel(relPath) {
  return fs.readFileSync(path.join(ROOT, relPath), 'utf8');
}

describe('PR #2 Production Privacy & Security Containment', () => {
  const portals = ['facility-pc', 'mother-portal', 'nurse-portal', 'super-admin-portal'];

  it('removes VITE_GEMINI_API_KEY and disables Sentry session replay in all 4 portal entry points', () => {
    for (const app of portals) {
      const mainSrc = readRel(`apps/${app}/src/main.jsx`);
      expect(mainSrc).not.toContain('VITE_GEMINI_API_KEY');
      expect(mainSrc).not.toContain('replayIntegration');
      expect(mainSrc).toMatch(/replaysSessionSampleRate:\s*0\b/);
      expect(mainSrc).toMatch(/replaysOnErrorSampleRate:\s*0\b/);
      expect(mainSrc).toContain('Sentry.init');
    }
  });

  it('removes direct browser Gemini API calls and VITE_GEMINI_API_KEY from api-client and legacy src', () => {
    for (const file of [
      'packages/api-client/supabaseClient.js',
      'packages/api-client/totoafyaClient.js',
      'src/api/supabaseClient.js',
      'src/api/totoafyaClient.js',
    ]) {
      const src = readRel(file);
      expect(src).not.toContain('VITE_GEMINI_API_KEY');
      expect(src).not.toContain('generativelanguage.googleapis.com');
    }
  });

  it('disables all chatbot components unconditionally before async feature flags load', () => {
    const chatbotFiles = [
      'apps/mother-portal/src/components/ai/PatientChatbot.jsx',
      'apps/facility-pc/src/components/ai/PatientChatbot.jsx',
      'apps/nurse-portal/src/components/ai/PatientChatbot.jsx',
      'apps/facility-pc/src/components/nurse/NurseChatbot.jsx',
      'apps/nurse-portal/src/components/nurse/NurseChatbot.jsx',
      'apps/mother-portal/src/pages/AIHealthAssistant.jsx',
      'src/components/ai/PatientChatbot.jsx',
      'src/components/nurse/NurseChatbot.jsx',
    ];
    for (const file of chatbotFiles) {
      const src = readRel(file);
      expect(src).toMatch(/AI_CHATBOT_CONTAINMENT_ACTIVE\s*=\s*true/);
    }
  });

  it('pauses live mother self-registration before Auth user creation or mothers insert', () => {
    for (const file of [
      'apps/mother-portal/src/pages/Onboarding.jsx',
      'packages/api-client/src/live/SupabaseDataClient.ts',
      'packages/api-client/supabaseClient.js',
      'src/api/supabaseClient.js',
    ]) {
      const src = readRel(file);
      expect(src).toContain('VITE_ENABLE_MOTHER_REGISTRATION');
    }
  });

  it('pauses nurse creation in FacilityNurses to prevent plaintext PIN writes', () => {
    const src = readRel('apps/facility-pc/src/components/facility/FacilityNurses.jsx');
    expect(src).toMatch(/NURSE_CREATION_PAUSED\s*=\s*true/);
  });

  it('pauses unhardened verify_and_activate_mother RPC while preserving signInWithPassword', () => {
    for (const file of ['packages/api-client/supabaseClient.js', 'packages/api-client/src/live/SupabaseDataClient.ts']) {
      const src = readRel(file);
      expect(src).toContain('VITE_ENABLE_MOTHER_ACTIVATION');
      expect(src).toContain('signInWithPassword');
    }
  });
});
