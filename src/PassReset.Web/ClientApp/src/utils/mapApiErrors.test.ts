import { describe, it, expect } from 'vitest';
import { mapApiErrors } from './mapApiErrors';
import { ApiErrorCode } from '../types/settings';

describe('mapApiErrors', () => {
  it('buckets a fielded error onto its matching field', () => {
    const errs = mapApiErrors(
      [{ errorCode: ApiErrorCode.InvalidCredentials, fieldName: 'CurrentPassword' }],
      { errorInvalidCredentials: 'Wrong password.' },
    );
    expect(errs).toEqual({ currentPassword: 'Wrong password.' });
  });

  it('routes an unfielded error to general', () => {
    const errs = mapApiErrors([{ errorCode: ApiErrorCode.LdapProblem }], {});
    expect(errs).toEqual({ general: 'Directory connection error.' });
  });

  it('maps each known fieldName to its FormErrors key', () => {
    const errs = mapApiErrors(
      [
        { errorCode: ApiErrorCode.UserNotFound, fieldName: 'Username' },
        { errorCode: ApiErrorCode.InvalidCredentials, fieldName: 'CurrentPassword' },
        { errorCode: ApiErrorCode.ComplexPassword, fieldName: 'NewPassword' },
        { errorCode: ApiErrorCode.FieldMismatch, fieldName: 'NewPasswordVerify' },
      ],
      {},
    );
    expect(Object.keys(errs).sort()).toEqual(
      ['currentPassword', 'newPassword', 'newPasswordVerify', 'username'].sort(),
    );
  });

  it('prefers the operator-configured alert string over the built-in default', () => {
    expect(
      mapApiErrors([{ errorCode: ApiErrorCode.PwnedPassword }], { errorPwnedPassword: 'Custom pwned.' }).general,
    ).toBe('Custom pwned.');
    expect(mapApiErrors([{ errorCode: ApiErrorCode.PwnedPassword }], {}).general).toMatch(/publicly known/i);
  });

  it('falls back to the unexpected-error message for an unmapped code', () => {
    expect(mapApiErrors([{ errorCode: 999 }], {}).general).toMatch(/unexpected error/i);
  });

  it('maps a production-redacted Generic error to a specific message that does not reveal whether the user exists', () => {
    const msg = mapApiErrors([{ errorCode: ApiErrorCode.Generic }], {}).general;
    expect(msg).toBe(
      'Your password could not be changed. Check your username and current password, and that the new password meets the policy.',
    );
  });

  it('maps BannedWord to a disallowed-word message', () => {
    expect(mapApiErrors([{ errorCode: ApiErrorCode.BannedWord }], {}).general).toBe(
      'The new password contains a word that is not allowed. Please choose another.',
    );
  });

  it('maps LocallyKnownPwned to the configured pwned-password message when set', () => {
    expect(
      mapApiErrors([{ errorCode: ApiErrorCode.LocallyKnownPwned }], { errorPwnedPassword: 'Custom pwned.' }).general,
    ).toBe('Custom pwned.');
  });

  it('maps LocallyKnownPwned to a default known-password message when none is configured', () => {
    expect(mapApiErrors([{ errorCode: ApiErrorCode.LocallyKnownPwned }], {}).general).toBe(
      'This password is publicly known. Please choose another.',
    );
  });

  it('lets the last error per field win', () => {
    const errs = mapApiErrors(
      [
        { errorCode: ApiErrorCode.InvalidCredentials, fieldName: 'CurrentPassword' },
        { errorCode: ApiErrorCode.AccountDisabled, fieldName: 'CurrentPassword' },
      ],
      {},
    );
    expect(errs.currentPassword).toMatch(/disabled/i);
  });
});
