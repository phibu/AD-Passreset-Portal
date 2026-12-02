import { describe, it, expect, afterEach, vi } from 'vitest';
import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { PasswordForm } from './PasswordForm';
import { ApiErrorCode } from '../types/settings';
import type { ClientSettings } from '../types/settings';
import { mockFetchByUrl } from '../test-utils/fetchMock';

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

function renderForm(overrides: Partial<ClientSettings> = {}) {
  const onSuccess = vi.fn();
  const settings = baseSettings(overrides);
  const utils = render(<PasswordForm settings={settings} onSuccess={onSuccess} />);
  return { ...utils, onSuccess, settings };
}

async function fillForm(
  user: ReturnType<typeof userEvent.setup>,
  values: { username?: string; current?: string; next?: string; verify?: string },
) {
  if (values.username !== undefined) {
    await user.type(screen.getByLabelText(/username/i), values.username);
  }
  if (values.current !== undefined) {
    await user.type(screen.getByLabelText(/current password/i), values.current);
  }
  if (values.next !== undefined) {
    await user.type(screen.getByLabelText(/^new password/i), values.next);
  }
  if (values.verify !== undefined) {
    await user.type(screen.getByLabelText(/re-enter new password/i), values.verify);
  }
}

describe('PasswordForm', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  it('renders all four fields and submit button', () => {
    renderForm();
    expect(screen.getByLabelText(/username/i)).toBeInTheDocument();
    expect(screen.getByLabelText(/current password/i)).toBeInTheDocument();
    expect(screen.getByLabelText(/^new password/i)).toBeInTheDocument();
    expect(screen.getByLabelText(/re-enter new password/i)).toBeInTheDocument();
    expect(screen.getByRole('button', { name: /change password/i })).toBeInTheDocument();
  });

  it('shows field-required errors on empty submit and does not call fetch', async () => {
    const fetchFn = vi.fn();
    vi.stubGlobal('fetch', fetchFn);
    const user = userEvent.setup();
    renderForm();

    await user.click(screen.getByRole('button', { name: /change password/i }));

    expect(await screen.findAllByText(/this field is required/i)).toHaveLength(4);
    expect(fetchFn).not.toHaveBeenCalled();
  });

  it('shows mismatch error when new password and confirm differ', async () => {
    const fetchFn = vi.fn();
    vi.stubGlobal('fetch', fetchFn);
    const user = userEvent.setup();
    renderForm();

    await fillForm(user, {
      username: 'jdoe',
      current: 'OldPass1!',
      next: 'NewPass1!',
      verify: 'Different2@',
    });
    await user.click(screen.getByRole('button', { name: /change password/i }));

    expect(await screen.findByText(/passwords do not match/i)).toBeInTheDocument();
    // The new-password blur legitimately triggers the HIBP pre-check (FEAT-004);
    // assert only that the password-change submit endpoint was never called.
    const submitCalls = fetchFn.mock.calls.filter(
      ([url]) => typeof url === 'string' && url === '/api/password',
    );
    expect(submitCalls).toHaveLength(0);
  });

  it('calls onSuccess when server returns empty errors array', async () => {
    // Route submit -> empty-errors success; fallback handles debounced HIBP
    // pre-call (useHibpCheck fires on new-password entry; on CI timing it can
    // consume a single mockFetchOnce before submit reaches the network).
    mockFetchByUrl(
      { '/api/password': { body: { errors: [] } } },
      { default: { body: '', init: { status: 200 } } },
    );
    const user = userEvent.setup();
    const { onSuccess } = renderForm();

    await fillForm(user, {
      username: 'jdoe',
      current: 'OldPass1!',
      next: 'NewPass1!',
      verify: 'NewPass1!',
    });
    await user.click(screen.getByRole('button', { name: /change password/i }));

    await waitFor(() => expect(onSuccess).toHaveBeenCalledTimes(1));
  });

  it('surfaces InvalidCredentials error on CurrentPassword field', async () => {
    // See sibling test comment — route submit explicitly so HIBP pre-call
    // (debounced from useHibpCheck on new-password entry) can't steal the mock.
    mockFetchByUrl(
      {
        '/api/password': {
          body: {
            errors: [
              { errorCode: ApiErrorCode.InvalidCredentials, fieldName: 'CurrentPassword' },
            ],
          },
        },
      },
      { default: { body: '', init: { status: 200 } } },
    );
    const user = userEvent.setup();
    const { onSuccess } = renderForm();

    await fillForm(user, {
      username: 'jdoe',
      current: 'wrong',
      next: 'NewPass1!',
      verify: 'NewPass1!',
    });
    await user.click(screen.getByRole('button', { name: /change password/i }));

    expect(await screen.findByText(/current password is incorrect/i)).toBeInTheDocument();
    expect(onSuccess).not.toHaveBeenCalled();
  });

  it('surfaces a general error alert when server returns unfielded error', async () => {
    // See sibling test comment — route submit explicitly so HIBP pre-call
    // (debounced from useHibpCheck on new-password entry) can't steal the mock.
    mockFetchByUrl(
      {
        '/api/password': {
          body: { errors: [{ errorCode: ApiErrorCode.LdapProblem }] },
        },
      },
      { default: { body: '', init: { status: 200 } } },
    );
    const user = userEvent.setup();
    const { onSuccess } = renderForm();

    await fillForm(user, {
      username: 'jdoe',
      current: 'OldPass1!',
      next: 'NewPass1!',
      verify: 'NewPass1!',
    });
    await user.click(screen.getByRole('button', { name: /change password/i }));

    expect(await screen.findByText(/directory connection error/i)).toBeInTheDocument();
    expect(onSuccess).not.toHaveBeenCalled();
  });

  it('shows the unexpected-error message, not the credential hint, when the server returns a non-JSON error page', async () => {
    mockFetchByUrl(
      {
        '/api/password': {
          body: '<html>500 Internal Server Error</html>',
          init: { status: 500, contentType: 'text/html' },
        },
      },
      { default: { body: '', init: { status: 200 } } },
    );
    const user = userEvent.setup();
    renderForm();

    await fillForm(user, {
      username: 'jdoe',
      current: 'OldPass1!',
      next: 'NewPass1!',
      verify: 'NewPass1!',
    });
    await user.click(screen.getByRole('button', { name: /change password/i }));

    expect(await screen.findByText(/unexpected error/i)).toBeInTheDocument();
    expect(screen.queryByText(/check your username/i)).not.toBeInTheDocument();
  });

  it('shows approaching-lockout warning banner when server signals ApproachingLockout', async () => {
    // Route submit explicitly so the debounced HIBP pre-call (useHibpCheck, fired on
    // new-password entry) can't steal the single mock — same 2026-04-20 CI race the
    // sibling InvalidCredentials/LdapProblem tests already guard against.
    mockFetchByUrl(
      {
        '/api/password': {
          body: {
            errors: [{ errorCode: ApiErrorCode.ApproachingLockout, fieldName: 'CurrentPassword' }],
          },
        },
      },
      { default: { body: '', init: { status: 200 } } },
    );
    const user = userEvent.setup();
    renderForm();

    await fillForm(user, {
      username: 'jdoe',
      current: 'wrong',
      next: 'NewPass1!',
      verify: 'NewPass1!',
    });
    await user.click(screen.getByRole('button', { name: /change password/i }));

    expect(await screen.findAllByText(/one more failed attempt/i)).not.toHaveLength(0);
  });

  it('shows PasswordTooRecentlyChanged message on BUG-002 error code', async () => {
    // Route submit explicitly (see sibling test) — the debounced HIBP call must not
    // consume the primary mock.
    mockFetchByUrl(
      {
        '/api/password': {
          body: { errors: [{ errorCode: ApiErrorCode.PasswordTooRecentlyChanged }] },
        },
      },
      { default: { body: '', init: { status: 200 } } },
    );
    const user = userEvent.setup();
    renderForm();

    await fillForm(user, {
      username: 'jdoe',
      current: 'OldPass1!',
      next: 'NewPass1!',
      verify: 'NewPass1!',
    });
    await user.click(screen.getByRole('button', { name: /change password/i }));

    expect(await screen.findByText(/changed too recently/i)).toBeInTheDocument();
  });

  it('fills both new-password fields when generate button clicked', async () => {
    const user = userEvent.setup();
    renderForm({ usePasswordGeneration: true, passwordEntropy: 16 });

    await user.click(screen.getByRole('button', { name: /generate password/i }));

    const newPassword = screen.getByLabelText(/^new password/i) as HTMLInputElement;
    const verify = screen.getByLabelText(/re-enter new password/i) as HTMLInputElement;
    expect(newPassword.value.length).toBeGreaterThanOrEqual(12);
    expect(newPassword.value).toBe(verify.value);
  });

  it('enforces minimumDistance when configured', async () => {
    const user = userEvent.setup();
    renderForm({ minimumDistance: 5 });

    await fillForm(user, {
      username: 'jdoe',
      current: 'Passw0rd!',
      next: 'Passw0rd@', // only 1 char different
      verify: 'Passw0rd@',
    });
    await user.click(screen.getByRole('button', { name: /change password/i }));

    expect(await screen.findByText(/too similar/i)).toBeInTheDocument();
  });

  describe('username helper text', () => {
    it('shows the configured helper text over the generated hint in email mode', () => {
      renderForm({
        useEmail: true,
        allowedUsernameAttributes: ['mail'],
        changePasswordForm: { usernameHelpblock: 'Use your Contoso email' },
      });
      expect(screen.getByText('Use your Contoso email')).toBeInTheDocument();
      expect(screen.queryByText('Enter your email address')).not.toBeInTheDocument();
    });

    it('shows the configured default-domain helper text over the generated hint in username mode', () => {
      renderForm({
        useEmail: false,
        allowedUsernameAttributes: ['samaccountname'],
        changePasswordForm: { usernameDefaultDomainHelperBlock: 'Use your CORP logon name' },
      });
      expect(screen.getByText('Use your CORP logon name')).toBeInTheDocument();
      expect(screen.queryByText('Enter your username (e.g. jdoe)')).not.toBeInTheDocument();
    });

    it('falls back to the general helper text in username mode when the default-domain field is empty', () => {
      renderForm({
        useEmail: false,
        allowedUsernameAttributes: ['samaccountname'],
        changePasswordForm: { usernameHelpblock: 'Use your CORP logon name', usernameDefaultDomainHelperBlock: '' },
      });
      expect(screen.getByText('Use your CORP logon name')).toBeInTheDocument();
    });

    it('shows the generated hint in email mode when the configured helper field is empty', () => {
      renderForm({
        useEmail: true,
        allowedUsernameAttributes: ['mail'],
        changePasswordForm: { usernameHelpblock: '' },
      });
      expect(screen.getByText('Enter your email address')).toBeInTheDocument();
    });

    it('shows the generated hint when the configured helper fields are empty', () => {
      renderForm({
        useEmail: false,
        allowedUsernameAttributes: ['samaccountname'],
        changePasswordForm: { usernameHelpblock: '', usernameDefaultDomainHelperBlock: '' },
      });
      expect(screen.getByText('Enter your username (e.g. jdoe)')).toBeInTheDocument();
    });
  });
  // Issue #113: the online pwned-password check can be switched off server-side.
  describe('pwned-password check switch', () => {
    function pwnedCheckCalls(fetchFn: ReturnType<typeof mockFetchByUrl>) {
      return fetchFn.mock.calls.filter(
        ([url]) => typeof url === 'string' && url.includes('/api/password/pwned-check'),
      );
    }

    it('checks the new password and shows the indicator by default', async () => {
      const fetchFn = mockFetchByUrl({
        '/api/password/pwned-check': { body: { suffixes: '', unavailable: false } },
      });
      const user = userEvent.setup();
      renderForm();

      await user.type(screen.getByLabelText(/^new password/i), 'NewPass1!');
      await user.tab();

      expect(await screen.findByText(/no known breaches found/i)).toBeInTheDocument();
      expect(pwnedCheckCalls(fetchFn)).toHaveLength(1);
    });

    it('does not call the pre-check endpoint or show an indicator when disabled', async () => {
      const fetchFn = mockFetchByUrl({
        '/api/password/pwned-check': { body: { suffixes: '', unavailable: false } },
      });
      const user = userEvent.setup();
      renderForm({ pwnedCheckEnabled: false });

      await user.type(screen.getByLabelText(/^new password/i), 'NewPass1!');
      await user.tab();
      // Wait past the 400 ms debounce so a scheduled check would have fired.
      await new Promise((r) => setTimeout(r, 600));

      expect(pwnedCheckCalls(fetchFn)).toHaveLength(0);
      expect(screen.queryByLabelText(/checking password breach status/i)).not.toBeInTheDocument();
      expect(screen.queryByText(/no known breaches found/i)).not.toBeInTheDocument();
    });

    it('treats a 404 from the pre-check endpoint as switched off, not as an outage', async () => {
      // A page loaded before the operator switched the check off still calls the
      // endpoint; its 404 must hide the indicator even when fail-closed warnings are on.
      mockFetchByUrl({
        '/api/password/pwned-check': { body: '', init: { status: 404 } },
      });
      const user = userEvent.setup();
      renderForm({ failOpenOnPwnedCheckUnavailable: false });

      await user.type(screen.getByLabelText(/^new password/i), 'NewPass1!');
      await user.tab();

      await waitFor(() =>
        expect(screen.queryByLabelText(/checking password breach status/i)).not.toBeInTheDocument(),
      );
      expect(screen.queryByText(/could not verify password safety/i)).not.toBeInTheDocument();
    });
  });
});
