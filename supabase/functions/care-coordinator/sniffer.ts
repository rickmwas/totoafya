/**
 * Pure TypeScript Obstetric & Neonatal Danger Sniffer and KDPA 2019 PII Redactor
 * Zero external dependencies — compatible with Deno Edge Functions and Node/Vitest.
 */

export const EMERGENCY_REGEX_PATTERNS = [
  { pattern: /\b(damu|bleeding|haemorrhage|spotting|(\w*tokwa\s+na\s+damu)|\w*toka\s+damu)\b/i, label: 'Vaginal Bleeding (Kutokwa na Damu)' },
  { pattern: /\b(kifafa|convulsions?|fits?|seizures?|degedege|eclampsia|\w*kakamaa)\b/i, label: 'Convulsions / Fits (Kifafa cha Mimba)' },
  { pattern: /\b(severe\s+headache|headache|(\w*umwa\s+na\s+kichwa(\s+sana)?)|(kichwa\s+(\w+\s+)?\w*uma(\s+sana)?))\b/i, label: 'Severe Headache (Kuumwa na Kichwa Sana)' },
  { pattern: /\b(blurred\s+vision|vision\s+loss|(kutoona|haoni|sioni)\s+vizuri|macho\s+(\w+\s+)?(hayaoni|kutoona\s+vizuri|sioni))\b/i, label: 'Blurred Vision (Kutoona Vizuri)' },
  { pattern: /\b(haisikiki|hasikiki|baby\s+stops?\s+moving|moves?\s+less|\w*acha\s+kucheza|hachezi|reduced\s+fetal\s+movement)\b/i, label: 'Reduced/Absent Fetal Movement (Mtoto Haisikiki)' },
  { pattern: /\b(unconscious(ness)?|(\w*poteza\s+fahamu)|\w*zirai|\w*zimia|fainting|collapse)\b/i, label: 'Loss of Consciousness (Kupoteza Fahamu)' },
  { pattern: /\b(severe\s+chest\s+pain|chest\s+pain|maumivu\s+(makali\s+ya\s+)?kifua|kifua\s+\w*uma(\s+sana)?)\b/i, label: 'Severe Chest Pain (Maumivu Makali ya Kifua)' },
  { pattern: /\b(high\s+fever|homa\s+kali|homa\s+ya\s+juu|chills|\w*tetemeka)\b/i, label: 'High Fever / Chills (Homa Kali)' },
  { pattern: /\b(severe\s+abdominal\s+pain|maumivu\s+makali\s+ya\s+tumbo|tumbo\s+\w*uma\s+sana)\b/i, label: 'Severe Abdominal Pain (Maumivu Makali ya Tumbo)' },
  { pattern: /\b(water\s+broke|maji\s+(\w*vunjika|\w*toka|\w*mwagika)|leaking\s+fluid|ruptured\s+membranes)\b/i, label: 'Leaking Fluid / Water Broke (Maji Kuvunjika)' },
  { pattern: /\b((\w*vimba\s+(uso|mikono))|((uso|mikono)\s+\w*vimba)|swelling\s+of\s+(face|hands)|facial\s+(edema|swelling))\b/i, label: 'Facial/Hand Swelling (Kuvimba Uso na Mikono)' },
  { pattern: /\b(difficulty\s+breathing|\w*pumua\s+kwa\s+shida|shindwa\s+kupumua|\w*shindwa\s+kupumua|shortness\s+of\s+breath)\b/i, label: 'Difficulty Breathing (Kupumua kwa Shida)' },
];

/**
 * KDPA 2019 Compliant PII Tokenization & Redaction
 * Converts names, national IDs, and telephone numbers to ephemeral tokens (tok_m_...)
 */
const PII_NAME_KEYS = new Set(['full_name', 'name', 'mother_name', 'caregiver_name', 'child_name', 'clinician_name']);
const PII_PHONE_KEYS = new Set(['phone', 'telephone', 'mobile', 'emergency_phone', 'facility_phone']);
const PII_ID_KEYS = new Set(['national_id', 'id_number', 'anc_number']);

function redactString(input: string): string {
  return input
    .replace(/(\+?254|0)[17]\d{8}\b/g, 'tok_m_phone_9832')
    .replace(/\b(id|national\s*id|kitambulisho)?\s*:?\s*(\d{6,8})\b/gi, 'tok_m_id_7411');
}

function redactContextValue(value: unknown, depth = 0): unknown {
  if (depth > 6 || value === null || value === undefined) return value;
  if (typeof value === 'string') return redactString(value);
  if (Array.isArray(value)) return value.map((item) => redactContextValue(item, depth + 1));
  if (typeof value === 'object') {
    const out: Record<string, unknown> = {};
    for (const [key, val] of Object.entries(value as Record<string, unknown>)) {
      const lowerKey = key.toLowerCase();
      if (PII_NAME_KEYS.has(lowerKey)) {
        out[key] = 'tok_m_name_3108';
      } else if (PII_PHONE_KEYS.has(lowerKey)) {
        out[key] = 'tok_m_phone_9832';
      } else if (PII_ID_KEYS.has(lowerKey)) {
        out[key] = 'tok_m_id_7411';
      } else {
        out[key] = redactContextValue(val, depth + 1);
      }
    }
    return out;
  }
  return value;
}

export function redactPII(
  prompt: string,
  context?: Record<string, any>
): { sanitizedPrompt: string; sanitizedContext: Record<string, any> } {
  const sanitizedPrompt = redactString(prompt);
  const sanitizedContext =
    context && typeof context === 'object'
      ? (redactContextValue(context, 0) as Record<string, any>)
      : {};

  return { sanitizedPrompt, sanitizedContext };
}

/**
 * Deterministic Server-Side Regex Emergency Sniffer
 */
export function snifferDangerSigns(text: string): { isEmergency: boolean; redFlags: string[] } {
  const redFlags: string[] = [];
  for (const { pattern, label } of EMERGENCY_REGEX_PATTERNS) {
    if (pattern.test(text)) {
      redFlags.push(label);
    }
  }
  return {
    isEmergency: redFlags.length > 0,
    redFlags,
  };
}
