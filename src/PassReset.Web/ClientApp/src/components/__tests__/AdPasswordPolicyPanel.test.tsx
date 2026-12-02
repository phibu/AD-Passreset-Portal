import { describe, it, expect, afterEach, vi } from 'vitest';
import { render, screen, waitFor } from '@testing-library/react';
import AdPasswordPolicyPanel from '../AdPasswordPolicyPanel';
import { PasswordForm } from '../PasswordForm';
import type { ClientSettings, PolicyResponse } from '../../types/settings';

/**
 * Plan 10-04 / STAB-021 — tests guaranteeing that:
 *  - When operators enable the panel (new default), it renders visibly from mount.
 *  - When operators opt out, it does not render.
 *  - In PasswordForm, the panel sits ABOVE the Username field.
 *  - The panel shows a skeleton placeholder while the policy is still loading.
 */

const samplePolicy: PolicyResponse = {
  minLength: 12,
  requiresComplexity: true,
  historyLength: 5,
  minAgeDays: 1,
  maxAgeDays: 90,
};

function baseSettings(overrides: Partial<ClientSettings> = {}): ClientSettings {
  return {
    usePasswordGeneration: false,
    minimumDistance: 0,
    passwordEntropy: 12,
    showPasswordMeter: false,
    minimumScore: 0,
    useEmail: false,
    ...overrides,
  };
}

function mockPolicyFetch(policy: PolicyResponse | null) {
  const fetchFn = vi.fn(async (url: RequestInfo | URL) => {
    if (typeof url === 'string' && url === '/api/password/policy') {
      return {
        ok: policy !== null,
        status: policy !== null ? 200 : 503,
        json: async () => policy,
      } as unknown as Response;
    }
    // Swallow any other request (HIBP precheck etc.) with an empty OK.
    return { ok: true, status: 200, json: async () => ({}) } as unknown as Response;
  });
  vi.stubGlobal('fetch', fetchFn);
  return fetchFn;
}

describe('AdPasswordPolicyPanel', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  it('renders a visible region when policy is loaded (panel_rendered_by_default)', () => {
    render(<AdPasswordPolicyPanel policy={samplePolicy} loading={false} />);
    const region = screen.getByRole('region', { name: /password requirements/i });
    expect(region).toBeInTheDocument();
  });

  it('renders nothing when operators disable the panel (panel_hidden_when_disabled)', () => {
    mockPolicyFetch(samplePolicy);
    render(
      <PasswordForm
        settings={baseSettings({ showAdPasswordPolicy: false })}
        onSuccess={vi.fn()}
      />,
    );
    expect(
      screen.queryByRole('region', { name: /password requirements/i }),
    ).toBeNull();
  });

  it('places the panel above the Username field in PasswordForm (panel_renders_above_username)', async () => {
    mockPolicyFetch(samplePolicy);
    render(
      <PasswordForm
        settings={baseSettings({ showAdPasswordPolicy: true })}
        onSuccess={vi.fn()}
      />,
    );

    const region = await screen.findByRole('region', {
      name: /password requirements/i,
    });
    const username = screen.getByLabelText(/username/i);

    // DOCUMENT_POSITION_FOLLOWING (4) => second arg comes AFTER first in document order.
    // Region must precede username => region.compareDocumentPosition(username) & 4 is truthy.
    const position = region.compareDocumentPosition(username);
    expect(position & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  });

  it('renders a placeholder while the policy is still loading (panel_skeleton_while_loading)', () => {
    const { container } = render(
      <AdPasswordPolicyPanel policy={null} loading={true} />,
    );
    // Skeleton renders a non-null element; the loading state must not collapse to null.
    expect(container.firstChild).not.toBeNull();
  });

  it('renders minimum age when minAgeDays > 0 (renders_minAgeDays_when_greater_than_zero)', () => {
    render(<AdPasswordPolicyPanel policy={{ ...samplePolicy, minAgeDays: 1, maxAgeDays: 0 }} loading={false} />);
    expect(screen.getByText(/minimum age/i)).toBeInTheDocument();
    expect(screen.getByText(/1 day/i)).toBeInTheDocument();
  });

  it('renders expiry when maxAgeDays > 0 (renders_maxAgeDays_when_greater_than_zero)', () => {
    render(<AdPasswordPolicyPanel policy={{ ...samplePolicy, minAgeDays: 0, maxAgeDays: 90 }} loading={false} />);
    expect(screen.getByText(/expires/i)).toBeInTheDocument();
    expect(screen.getByText(/90/)).toBeInTheDocument();
  });

  it('hides age constraints when both are zero (hides_age_constraints_when_zero)', () => {
    render(<AdPasswordPolicyPanel policy={{ ...samplePolicy, minAgeDays: 0, maxAgeDays: 0 }} loading={false} />);
    expect(screen.queryByText(/minimum age/i)).toBeNull();
    expect(screen.queryByText(/expires/i)).toBeNull();
  });

  it('hides the panel once loading resolves with no policy payload', async () => {
    mockPolicyFetch(null);
    render(
      <PasswordForm
        settings={baseSettings({ showAdPasswordPolicy: true })}
        onSuccess={vi.fn()}
      />,
    );
    // When the fetch resolves to null, AdPasswordPolicyPanel fails closed.
    await waitFor(() =>
      expect(
        screen.queryByRole('region', { name: /password requirements/i }),
      ).toBeNull(),
    );
  });
  // Issue #114: operator-configurable requirement text.
  describe('configurable requirement text', () => {
    function lines() {
      const region = screen.getByRole('region', { name: /password requirements/i });
      return Array.from(region.querySelectorAll('li')).map((li) => li.textContent);
    }

    it('renders the built-in text when nothing is configured', () => {
      render(<AdPasswordPolicyPanel policy={samplePolicy} loading={false} />);
      expect(lines()).toEqual([
        'Minimum 12 characters',
        'Must include uppercase, lowercase, number, and symbol',
        'Cannot reuse last 5 passwords',
        'Minimum age: 1 day(s) before it can be changed again',
        'Password expires after 90 days',
      ]);
    });

    it('replaces an overridden line and substitutes {0} with the live policy value', () => {
      render(
        <AdPasswordPolicyPanel
          policy={samplePolicy}
          loading={false}
          text={{
            minLength: 'Mindestens {0} Zeichen',
            requiresComplexity: 'Groß- und Kleinbuchstaben, Ziffer und Sonderzeichen',
            historyLength: 'Nicht eines der letzten {0} Kennwörter',
            minAgeDays: 'Frühestens nach {0} Tag(en) wieder änderbar',
            maxAgeDays: 'Läuft nach {0} Tagen ab',
          }}
        />,
      );
      expect(lines()).toEqual([
        'Mindestens 12 Zeichen',
        'Groß- und Kleinbuchstaben, Ziffer und Sonderzeichen',
        'Nicht eines der letzten 5 Kennwörter',
        'Frühestens nach 1 Tag(en) wieder änderbar',
        'Läuft nach 90 Tagen ab',
      ]);
    });

    it('falls back to the built-in text for unset or empty entries', () => {
      render(
        <AdPasswordPolicyPanel
          policy={samplePolicy}
          loading={false}
          text={{ minLength: 'At least {0} characters', historyLength: '' }}
        />,
      );
      expect(lines()).toEqual([
        'At least 12 characters',
        'Must include uppercase, lowercase, number, and symbol',
        'Cannot reuse last 5 passwords',
        'Minimum age: 1 day(s) before it can be changed again',
        'Password expires after 90 days',
      ]);
    });

    it('uses the configured text on the Change form', async () => {
      mockPolicyFetch(samplePolicy);
      render(
        <PasswordForm
          settings={baseSettings({
            showAdPasswordPolicy: true,
            passwordRequirements: { minLength: 'At least {0} characters' },
          })}
          onSuccess={vi.fn()}
        />,
      );
      expect(await screen.findByText('At least 12 characters')).toBeInTheDocument();
    });
  });
});
