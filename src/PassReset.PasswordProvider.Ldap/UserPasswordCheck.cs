namespace PassReset.PasswordProvider.Ldap;

/// <summary>Result of <see cref="ILdapSession.CheckUserPassword"/>, the pre-change password check.</summary>
public enum UserPasswordCheck
{
    /// <summary>The password is correct (also when it has expired or must change at next logon).</summary>
    Correct,

    /// <summary>The directory rejected the credentials (LDAP result 49).</summary>
    Wrong,

    /// <summary>The check could not run (server down, TLS or connection failure): no verdict on the password.</summary>
    Unavailable,
}
