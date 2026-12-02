import { describe, it, expect, vi, afterEach } from 'vitest';
import { render, screen, fireEvent, waitFor } from '@testing-library/react';
import { StatusView } from './StatusView';
import * as client from '../api/client';
import type { ClientSettings } from '../types/settings';
import { ApiErrorCode } from '../types/settings';
import { lockoutWarning } from '../utils/mapApiErrors';

const settings = { recaptcha: { enabled: false } } as unknown as ClientSettings;

afterEach(() => vi.restoreAllMocks());

describe('StatusView', () => {
  it('shows resolved expiry and a change-password action on success', async () => {
    const future = new Date(Date.now() + 12 * 24 * 60 * 60 * 1000).toISOString();
    vi.spyOn(client, 'checkStatus').mockResolvedValue({
      authenticated: true,
      expiresUtc: future,
      neverExpires: false,
      source: 'Resolved',
      policy: null,
    });

    render(<StatusView settings={settings} onChangePassword={() => {}} />);
    fireEvent.change(screen.getByLabelText(/username/i), { target: { value: 'alice' } });
    fireEvent.change(screen.getByLabelText(/current password/i), { target: { value: 'pw' } });
    fireEvent.click(screen.getByRole('button', { name: /check status/i }));

    await waitFor(() => expect(screen.getByText(/expires/i)).toBeInTheDocument());
    expect(screen.getByRole('button', { name: /change password/i })).toBeInTheDocument();
  });

  it('shows "does not expire" text when neverExpires is true', async () => {
    vi.spyOn(client, 'checkStatus').mockResolvedValue({
      authenticated: true,
      expiresUtc: null,
      neverExpires: true,
      source: 'Resolved',
      policy: null,
    });

    render(<StatusView settings={settings} onChangePassword={() => {}} />);
    fireEvent.change(screen.getByLabelText(/username/i), { target: { value: 'alice' } });
    fireEvent.change(screen.getByLabelText(/current password/i), { target: { value: 'pw' } });
    fireEvent.click(screen.getByRole('button', { name: /check status/i }));

    await waitFor(() => expect(screen.getByText(/does not expire/i)).toBeInTheDocument());
  });

  it('appends the domain-default caveat when source is DomainDefault', async () => {
    const future = new Date(Date.now() + 5 * 24 * 60 * 60 * 1000).toISOString();
    vi.spyOn(client, 'checkStatus').mockResolvedValue({
      authenticated: true,
      expiresUtc: future,
      neverExpires: false,
      source: 'DomainDefault',
      policy: null,
    });

    render(<StatusView settings={settings} onChangePassword={() => {}} />);
    fireEvent.change(screen.getByLabelText(/username/i), { target: { value: 'alice' } });
    fireEvent.change(screen.getByLabelText(/current password/i), { target: { value: 'pw' } });
    fireEvent.click(screen.getByRole('button', { name: /check status/i }));

    await waitFor(() => expect(screen.getByText(/domain default policy/i)).toBeInTheDocument());
  });

  it('calls onChangePassword with the username when the action is clicked', async () => {
    const future = new Date(Date.now() + 3 * 24 * 60 * 60 * 1000).toISOString();
    vi.spyOn(client, 'checkStatus').mockResolvedValue({
      authenticated: true,
      expiresUtc: future,
      neverExpires: false,
      source: 'Resolved',
      policy: null,
    });
    const onChangePassword = vi.fn();

    render(<StatusView settings={settings} onChangePassword={onChangePassword} />);
    fireEvent.change(screen.getByLabelText(/username/i), { target: { value: 'alice' } });
    fireEvent.change(screen.getByLabelText(/current password/i), { target: { value: 'pw' } });
    fireEvent.click(screen.getByRole('button', { name: /check status/i }));

    await waitFor(() => expect(screen.getByRole('button', { name: /change password/i })).toBeInTheDocument());
    fireEvent.click(screen.getByRole('button', { name: /change password/i }));
    expect(onChangePassword).toHaveBeenCalledWith('alice');
  });

  it('shows a single generic error on failure (no enumeration)', async () => {
    vi.spyOn(client, 'checkStatus').mockResolvedValue({ errors: [{ errorCode: 0 }] });

    render(<StatusView settings={settings} onChangePassword={() => {}} />);
    fireEvent.change(screen.getByLabelText(/username/i), { target: { value: 'nope' } });
    fireEvent.change(screen.getByLabelText(/current password/i), { target: { value: 'x' } });
    fireEvent.click(screen.getByRole('button', { name: /check status/i }));

    await waitFor(() => expect(screen.getByText(/invalid username or password/i)).toBeInTheDocument());
    expect(screen.queryByText(/expires/i)).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: /change password/i })).not.toBeInTheDocument();
  });

  describe('lockout codes', () => {
    const lockoutSettings = {
      ...settings,
      alerts: {
        errorApproachingLockout: 'Configured: one more try locks you out.',
        errorPortalLockout: 'Configured: you are locked out for a while.',
      },
    } as ClientSettings;

    async function submitWithError(errorCode: number) {
      vi.spyOn(client, 'checkStatus').mockResolvedValue({ errors: [{ errorCode }] });
      render(<StatusView settings={lockoutSettings} onChangePassword={() => {}} />);
      fireEvent.change(screen.getByLabelText(/username/i), { target: { value: 'alice' } });
      fireEvent.change(screen.getByLabelText(/current password/i), { target: { value: 'x' } });
      fireEvent.click(screen.getByRole('button', { name: /check status/i }));
    }

    it('shows the configured approaching-lockout warning for ApproachingLockout', async () => {
      await submitWithError(ApiErrorCode.ApproachingLockout);

      expect(await screen.findByText('Configured: one more try locks you out.')).toBeInTheDocument();
      expect(screen.queryByText(/invalid username or password/i)).not.toBeInTheDocument();
    });

    it('shows the configured portal-lockout message for PortalLockout', async () => {
      await submitWithError(ApiErrorCode.PortalLockout);

      expect(await screen.findByText('Configured: you are locked out for a while.')).toBeInTheDocument();
      expect(screen.queryByText(/invalid username or password/i)).not.toBeInTheDocument();
    });

    it('shows ApproachingLockout as a warning', async () => {
      await submitWithError(ApiErrorCode.ApproachingLockout);
      expect((await screen.findByRole('alert')).className).toMatch(/Warning/);
    });

    it('shows PortalLockout as an error', async () => {
      await submitWithError(ApiErrorCode.PortalLockout);
      expect((await screen.findByRole('alert')).className).toMatch(/Error/);
    });

    it('uses the same default warning as the Change form banner when no text is configured', async () => {
      vi.spyOn(client, 'checkStatus').mockResolvedValue({ errors: [{ errorCode: ApiErrorCode.ApproachingLockout }] });
      render(<StatusView settings={settings} onChangePassword={() => {}} />);
      fireEvent.change(screen.getByLabelText(/username/i), { target: { value: 'alice' } });
      fireEvent.change(screen.getByLabelText(/current password/i), { target: { value: 'x' } });
      fireEvent.click(screen.getByRole('button', { name: /check status/i }));

      expect(await screen.findByText(lockoutWarning(undefined))).toBeInTheDocument();
    });

    it('keeps the single generic message for a non-lockout code such as UserNotFound', async () => {
      await submitWithError(ApiErrorCode.UserNotFound);

      expect(await screen.findByText(/invalid username or password/i)).toBeInTheDocument();
      expect(screen.queryByText(/configured:/i)).not.toBeInTheDocument();
    });
  });

  it('uses the configured requirement text in the policy panel (issue #114)', async () => {
    vi.spyOn(client, 'checkStatus').mockResolvedValue({
      authenticated: true,
      expiresUtc: null,
      neverExpires: true,
      source: 'Resolved',
      policy: { minLength: 14, requiresComplexity: false, historyLength: 0, minAgeDays: 0, maxAgeDays: 0 },
    });
    const custom = {
      ...settings,
      passwordRequirements: { minLength: 'Mindestens {0} Zeichen' },
    } as ClientSettings;

    render(<StatusView settings={custom} onChangePassword={() => {}} />);
    fireEvent.change(screen.getByLabelText(/username/i), { target: { value: 'alice' } });
    fireEvent.change(screen.getByLabelText(/current password/i), { target: { value: 'pw' } });
    fireEvent.click(screen.getByRole('button', { name: /check status/i }));

    expect(await screen.findByText('Mindestens 14 Zeichen')).toBeInTheDocument();
  });
});
