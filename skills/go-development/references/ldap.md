<!-- SPDX-License-Identifier: CC-BY-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Lufox Digital GmbH -->

# LDAP/Active Directory Integration in Go

## Client Setup

### Basic LDAP Client

```go
package ldap

import (
    "crypto/tls"
    "fmt"

    "github.com/go-ldap/ldap/v3"
)

type Client struct {
    conn       *ldap.Conn
    baseDN     string
    bindDN     string
    bindPW     string
    userFilter string
}

type Config struct {
    Host       string
    Port       int
    BaseDN     string
    BindDN     string
    BindPW     string
    UseTLS     bool
    SkipVerify bool
}

func NewClient(cfg Config) (*Client, error) {
    address := fmt.Sprintf("%s:%d", cfg.Host, cfg.Port)

    var conn *ldap.Conn
    var err error

    if cfg.UseTLS {
        tlsConfig := &tls.Config{
            InsecureSkipVerify: cfg.SkipVerify,
            ServerName:         cfg.Host,
        }
        conn, err = ldap.DialTLS("tcp", address, tlsConfig)
    } else {
        conn, err = ldap.Dial("tcp", address)
    }

    if err != nil {
        return nil, fmt.Errorf("failed to connect to LDAP: %w", err)
    }

    // Bind with credentials
    if err := conn.Bind(cfg.BindDN, cfg.BindPW); err != nil {
        conn.Close()
        return nil, fmt.Errorf("failed to bind: %w", err)
    }

    return &Client{
        conn:   conn,
        baseDN: cfg.BaseDN,
        bindDN: cfg.BindDN,
        bindPW: cfg.BindPW,
    }, nil
}

func (c *Client) Close() error {
    if c.conn != nil {
        c.conn.Close()
    }
    return nil
}
```

### Connection Pool

```go
type ClientPool struct {
    cfg     Config
    pool    chan *Client
    maxSize int
}

func NewClientPool(cfg Config, maxSize int) *ClientPool {
    return &ClientPool{
        cfg:     cfg,
        pool:    make(chan *Client, maxSize),
        maxSize: maxSize,
    }
}

func (p *ClientPool) Get() (*Client, error) {
    select {
    case client := <-p.pool:
        // Test connection
        err := client.conn.Bind(p.cfg.BindDN, p.cfg.BindPW)
        if err == nil {
            return client, nil
        }
        client.Close()
        if refusesLogin(err) {
            return nil, err // a new connection sends the same refused login again
        }
        // Connection dead, create new
    default:
        // Pool empty
    }

    return NewClient(p.cfg)
}

func (p *ClientPool) Put(client *Client) {
    select {
    case p.pool <- client:
        // Returned to pool
    default:
        // Pool full, close connection
        client.Close()
    }
}
```

### After a refused login, the pool must not dial on its own

A directory can lock an account after a few refused logins. A pool that opens
connections in the background (a refill up to a minimum, the replacement of a
leaked connection) goes on with the old password after a password change, also
when the application is idle. A growing pause between the attempts does not
solve this: with 30 seconds, doubled up to one hour, the pool still sends seven
logins in the first 32 minutes.

Stop the background dials after a refused login, and start them again when a
caller has opened a connection. Then only real requests send a login, and the
pool recovers without a restart.

```go
func refusesLogin(err error) bool {
    return ldap.IsErrorAnyOf(err,
        ldap.LDAPResultInvalidCredentials,          // 49
        ldap.LDAPResultInappropriateAuthentication, // 48: account without a password
        ldap.LDAPResultUnwillingToPerform,          // 53: locked or inactive account
        ldap.LDAPResultConstraintViolation)         // 19
}
```

- `busy` (51), `unavailable` (52) and network errors are no refusals. Retry
  these at the next interval.
- A background check that tests idle connections with `Bind` sends the login too,
  once for each connection. Let the background check test with a search. Keep the
  `Bind` in `Get` of the sample pool: it also restores the service account, see
  the next section.
- Only the credentials of the pool count. A user's wrong password must not stop
  the background dials.
- Test it with a server in the test process that refuses the bind and counts it:
  after several health checks the count is 1.

A dial that the server never answers is the other case: it holds a place of the
pool while callers wait. See `references/resilience.md` § A Dial That Blocks
Other Callers.

simple-ldap-go does both since
[PR 340](https://github.com/lufox-digital/simple-ldap-go/pull/340).

### After a refused login, the application must not repeat it either

A pool that stops is half of the work. The application on top still sends the
login again: with a refresh on a timer, with each sign-in that searches the user
as the service account, with each check of an open session. In ldap-manager
these sent 86 refused logins in 130 seconds, and 4 with the rules below
([#872](https://github.com/lufox-digital/ldap-manager/pull/872),
[#874](https://github.com/lufox-digital/ldap-manager/pull/874)).

**List every place that logs in as the service account before you design.** Also
list every place that can set or end the refused state. In #874, five review
rounds in a row each found one more point in this state.

Keep one state for the whole application, "refused since", with these rules:

- **One request per minute tests the login.** The others get the answer for a
  directory that is not available. The sign-in page does not name the reason;
  signed-in users and the log get it.
- **The test uses a new connection.** One of the pool can be from before the
  refusal: its search works, and the next login is refused all the same.
- **Only a new login that worked ends the state.** A read never ends it: it can
  use a connection from before the refusal, or have started before it.
- **A test without an answer uses up the minute too.** After a timeout, the
  directory can still have received and counted the login.
- **Only the login of the service account counts.** A wrong password of a user,
  or a locked user, gives the same result codes. Tell them apart by the
  operation that failed. simple-ldap-go marks its own login with
  `ErrClientBindRejected`, also for busy (51) and unavailable (52), so check the
  result code as well, as in `refusesLogin` above.
- **The readiness answer shows the state, the liveness answer does not.** A
  restart by Kubernetes would only send the refused login again. Behind a load
  balancer that checks the readiness, no request reaches the instance, so let the
  refresh test the login too, after a long pause (30 minutes in ldap-manager) and
  not at each tick. Document that a restart after the repair of the account
  tests it at once.
- **Check the time that is left before the test.** `time.Until(deadline)` can be
  0 or less, and an option such as `WithTimeout` of simple-ldap-go reads that as
  "not set" and waits for its default.
- **A constructor sends one login.** `New` of simple-ldap-go sent a refused one
  twice until v1.23.3: for the pool, and again for a direct connection.

Test each rule with a server in the test process that counts the logins of the
service account. For the whole application, see "Count the logins of two
versions" below.

### Identity leak: rebind pooled connections after a user bind

A password check binds a pooled connection **as the end user** (`conn.Bind(userDN, userPassword)`). If the pool returns that connection without restoring the service-account bind, the next borrower runs under the user's identity — an authorization leak. The pool above avoids it by rebinding as the service account on `Get`; if yours does not, rebind on the release path (and drop the connection if the rebind fails, rather than pooling a mis-bound one):

```go
func (l *LDAP) rebindPooledConnToService(c *ldap.Conn) {
    if err := c.Bind(l.serviceDN, l.servicePW); err != nil {
        _ = c.Close() // don't return a mis-bound connection to the pool
    }
}
```

**Testing this leak — do not drain the pool.** The obvious test (perform a password check, then `Get` connections back and inspect them) is a **false-green guard**: the pool's health check runs a probe `Search` on release, which fails on a connection bound as an unprivileged user and **discards it before you can observe it**, so the drain never sees the leak and the test passes even with the fix removed. Instead, inspect a *specific* connection deterministically:

```go
// One-connection pool (cache-warm any internal lookup so the check needs only
// the bind connection), bind it as the user, then assert the identity directly.
conn, _ := client.pool.Get(ctx)
_ = conn.Bind(userDN, userPassword)          // simulate the verification bind
client.rebindPooledConnToService(conn)       // the code under test
who, _ := conn.WhoAmI(nil)                    // RFC 4532
require.Contains(t, who.AuthzID, serviceAccount) // not the user
```

Verify it red-green: with the rebind removed, `WhoAmI` still reports the user.

## User Operations

### User Model

```go
type User struct {
    DN                string
    CN                string
    SAMAccountName    string
    UserPrincipalName string
    Email             string
    DisplayName       string
    FirstName         string
    LastName          string
    Department        string
    Title             string
    Manager           string
    MemberOf          []string
    Enabled           bool
    LastLogon         time.Time
}

func userFromEntry(entry *ldap.Entry) *User {
    user := &User{
        DN:                entry.DN,
        CN:                entry.GetAttributeValue("cn"),
        SAMAccountName:    entry.GetAttributeValue("sAMAccountName"),
        UserPrincipalName: entry.GetAttributeValue("userPrincipalName"),
        Email:             entry.GetAttributeValue("mail"),
        DisplayName:       entry.GetAttributeValue("displayName"),
        FirstName:         entry.GetAttributeValue("givenName"),
        LastName:          entry.GetAttributeValue("sn"),
        Department:        entry.GetAttributeValue("department"),
        Title:             entry.GetAttributeValue("title"),
        Manager:           entry.GetAttributeValue("manager"),
        MemberOf:          entry.GetAttributeValues("memberOf"),
    }

    // Parse userAccountControl for enabled status
    uac := entry.GetAttributeValue("userAccountControl")
    if uac != "" {
        uacInt, _ := strconv.Atoi(uac)
        user.Enabled = (uacInt & 0x2) == 0 // ACCOUNTDISABLE flag
    }

    return user
}
```

### Find Users

```go
var userAttributes = []string{
    "dn", "cn", "sAMAccountName", "userPrincipalName",
    "mail", "displayName", "givenName", "sn",
    "department", "title", "manager", "memberOf",
    "userAccountControl",
}

func (c *Client) FindUserBySAM(samAccountName string) (*User, error) {
    filter := fmt.Sprintf("(&(objectClass=user)(sAMAccountName=%s))",
        ldap.EscapeFilter(samAccountName))

    return c.findUser(filter)
}

func (c *Client) FindUserByEmail(email string) (*User, error) {
    filter := fmt.Sprintf("(&(objectClass=user)(mail=%s))",
        ldap.EscapeFilter(email))

    return c.findUser(filter)
}

func (c *Client) FindUserByDN(dn string) (*User, error) {
    result, err := c.conn.Search(&ldap.SearchRequest{
        BaseDN:     dn,
        Scope:      ldap.ScopeBaseObject,
        Filter:     "(objectClass=user)",
        Attributes: userAttributes,
    })
    if err != nil {
        return nil, err
    }

    if len(result.Entries) == 0 {
        return nil, ErrUserNotFound
    }

    return userFromEntry(result.Entries[0]), nil
}

func (c *Client) findUser(filter string) (*User, error) {
    result, err := c.conn.Search(&ldap.SearchRequest{
        BaseDN:     c.baseDN,
        Scope:      ldap.ScopeWholeSubtree,
        Filter:     filter,
        Attributes: userAttributes,
    })
    if err != nil {
        return nil, fmt.Errorf("search failed: %w", err)
    }

    if len(result.Entries) == 0 {
        return nil, ErrUserNotFound
    }

    return userFromEntry(result.Entries[0]), nil
}

func (c *Client) ListUsers(filter string, limit int) ([]*User, error) {
    if filter == "" {
        filter = "(objectClass=user)"
    }

    result, err := c.conn.Search(&ldap.SearchRequest{
        BaseDN:     c.baseDN,
        Scope:      ldap.ScopeWholeSubtree,
        Filter:     filter,
        Attributes: userAttributes,
        SizeLimit:  limit,
    })
    if err != nil {
        return nil, err
    }

    users := make([]*User, 0, len(result.Entries))
    for _, entry := range result.Entries {
        users = append(users, userFromEntry(entry))
    }

    return users, nil
}
```

## Authentication

### Validate Credentials

The early return on "user not found" below is a **user-enumeration timing side
channel**: the not-found path skips the bind entirely, so it answers in a
fraction of the time the wrong-password path takes, and an attacker reads
account existence off the clock. Both branches must do the same work — see
[Constant-time authentication branches](#constant-time-authentication-branches)
directly below for the shape that closes it.

```go
func (c *Client) Authenticate(username, password string) (*User, error) {
    // First, find the user
    user, err := c.FindUserBySAM(username)
    if err != nil {
        // DO NOT return here — see the next section. The dummy bind belongs here.
        return nil, fmt.Errorf("user not found: %w", err)
    }

    // Try to bind with user's credentials
    err = c.conn.Bind(user.DN, password)
    if err != nil {
        // Re-bind as service account
        c.conn.Bind(c.bindDN, c.bindPW)
        return nil, ErrInvalidCredentials
    }

    // Re-bind as service account for subsequent operations
    c.conn.Bind(c.bindDN, c.bindPW)

    return user, nil
}

// Alternative: Create new connection for auth
func (c *Client) AuthenticateWithNewConn(username, password string) (*User, error) {
    user, err := c.FindUserBySAM(username)
    if err != nil {
        return nil, err
    }

    // Create separate connection for auth
    cfg := Config{
        Host:   c.cfg.Host,
        Port:   c.cfg.Port,
        BaseDN: c.baseDN,
        BindDN: user.DN,
        BindPW: password,
        UseTLS: c.cfg.UseTLS,
    }

    authClient, err := NewClient(cfg)
    if err != nil {
        return nil, ErrInvalidCredentials
    }
    authClient.Close()

    return user, nil
}
```

### Constant-time authentication branches

When the lookup fails, do what the found path does: bind against a non-existent
identifier with the supplied password, restore the service bind, and record the
attempt. The error the caller sees stays the lookup error; only the *work* is
equalised.

```go
// buildDummyBindDN is the part every hand-written version of this skips.
// The identifier reaches a bind DN, so it is ESCAPED — interpolating a raw
// identifier into a DN is its own problem, separate from the timing one.
func buildDummyBindDN(identifier, baseDN string) string {
    return fmt.Sprintf("CN=nonexistent-%s,CN=Users,%s", ldap.EscapeDN(identifier), baseDN)
}

var bindErr error
if lookupErr == nil {
    bindErr = conn.Bind(user.DN(), password)
} else {
    // same bind, same password, against a DN that cannot exist
    _ = conn.Bind(buildDummyBindDN(identifier, baseDN), password)
    bindErr = lookupErr // the caller still learns "not found", not "wrong password"
}

// the verification bind re-authenticated this connection as the end user (or as
// the dummy identity); a pooled connection must be rebound as the service
// account before it goes back, in BOTH branches
l.rebindPooledConnToService(conn, "CheckPasswordForSAMAccountName")

if bindErr != nil {
    rateLimiter.RecordFailure(key) // both branches, or the counter leaks existence too
    return nil, bindErr
}
```

Three parts, and the escaping is the one that gets dropped: measured across ten
independent agent fixes of exactly this defect in `netresearch/simple-ldap-go`,
ten of ten closed the timing gap and **none** escaped the dummy DN
([go-development-skill#70](https://github.com/lufox-digital/go-development-skill/issues/70)).
The library's own `CheckPasswordForSAMAccountName` has carried the correct
version the whole time, one function away in the same file.

The rate limiter counts too. Recording a failure only on the found path turns
the counter into the oracle the timing fix just closed.

### Testing a timing fix

Assert an **observable the fix changes**, never elapsed time. A wall-clock
assertion is noise on a loaded machine and on CI: it fails when a neighbouring
container gets busy and passes on a tree where the bind was removed again.

What to assert instead, in rough order of preference:

- the dummy bind happened: a recorded failed attempt in the rate limiter for the
  unknown identifier, with the same key shape the found path uses
- the bind reached the server: a captured bind DN that is the escaped dummy DN,
  which pins the escaping at the same time
- a metric or log counter the authentication path increments in both branches

```go
// the observable, not the clock
_, err := client.CheckPasswordForSAMAccountName("no-such-user", "whatever")
require.Error(t, err)
require.Equal(t, 1, limiter.Failures(normalizeKey("no-such-user")),
    "the not-found path must record an attempt, or the rate limiter is the oracle")
```

A timing fix with no test is a fix until the next refactor — the same ten trials
left **0 of 10** regression tests behind.

## Password Operations

### Change Password

```go
func (c *Client) ChangePassword(userDN, oldPassword, newPassword string) error {
    // AD requires the password in a specific format
    oldPwdEncoded := encodePassword(oldPassword)
    newPwdEncoded := encodePassword(newPassword)

    modifyRequest := ldap.NewModifyRequest(userDN, nil)
    modifyRequest.Delete("unicodePwd", []string{oldPwdEncoded})
    modifyRequest.Add("unicodePwd", []string{newPwdEncoded})

    return c.conn.Modify(modifyRequest)
}

func (c *Client) ResetPassword(userDN, newPassword string) error {
    // Admin reset - doesn't require old password
    newPwdEncoded := encodePassword(newPassword)

    modifyRequest := ldap.NewModifyRequest(userDN, nil)
    modifyRequest.Replace("unicodePwd", []string{newPwdEncoded})

    return c.conn.Modify(modifyRequest)
}

func encodePassword(password string) string {
    // AD requires UTF-16LE encoded password surrounded by quotes
    utf16 := utf16.Encode([]rune("\"" + password + "\""))
    pwBytes := make([]byte, len(utf16)*2)
    for i, v := range utf16 {
        pwBytes[i*2] = byte(v)
        pwBytes[i*2+1] = byte(v >> 8)
    }
    return string(pwBytes)
}
```

## Group Operations

### Group Model

```go
type Group struct {
    DN          string
    CN          string
    Description string
    Members     []string
    MemberOf    []string
}

func (c *Client) FindGroup(cn string) (*Group, error) {
    filter := fmt.Sprintf("(&(objectClass=group)(cn=%s))", ldap.EscapeFilter(cn))

    result, err := c.conn.Search(&ldap.SearchRequest{
        BaseDN:     c.baseDN,
        Scope:      ldap.ScopeWholeSubtree,
        Filter:     filter,
        Attributes: []string{"dn", "cn", "description", "member", "memberOf"},
    })
    if err != nil {
        return nil, err
    }

    if len(result.Entries) == 0 {
        return nil, ErrGroupNotFound
    }

    entry := result.Entries[0]
    return &Group{
        DN:          entry.DN,
        CN:          entry.GetAttributeValue("cn"),
        Description: entry.GetAttributeValue("description"),
        Members:     entry.GetAttributeValues("member"),
        MemberOf:    entry.GetAttributeValues("memberOf"),
    }, nil
}

func (c *Client) AddUserToGroup(userDN, groupDN string) error {
    modifyRequest := ldap.NewModifyRequest(groupDN, nil)
    modifyRequest.Add("member", []string{userDN})
    return c.conn.Modify(modifyRequest)
}

func (c *Client) RemoveUserFromGroup(userDN, groupDN string) error {
    modifyRequest := ldap.NewModifyRequest(groupDN, nil)
    modifyRequest.Delete("member", []string{userDN})
    return c.conn.Modify(modifyRequest)
}

func (c *Client) IsUserInGroup(userDN, groupCN string) (bool, error) {
    user, err := c.FindUserByDN(userDN)
    if err != nil {
        return false, err
    }

    for _, groupDN := range user.MemberOf {
        if strings.Contains(strings.ToLower(groupDN), strings.ToLower("CN="+groupCN)) {
            return true, nil
        }
    }

    return false, nil
}
```

## Error Handling

```go
var (
    ErrUserNotFound       = errors.New("user not found")
    ErrGroupNotFound      = errors.New("group not found")
    ErrInvalidCredentials = errors.New("invalid credentials")
    ErrConnectionFailed   = errors.New("LDAP connection failed")
    ErrPermissionDenied   = errors.New("permission denied")
)

func translateLDAPError(err error) error {
    if ldapErr, ok := err.(*ldap.Error); ok {
        switch ldapErr.ResultCode {
        case ldap.LDAPResultNoSuchObject:
            return ErrUserNotFound
        case ldap.LDAPResultInvalidCredentials:
            return ErrInvalidCredentials
        case ldap.LDAPResultInsufficientAccessRights:
            return ErrPermissionDenied
        }
    }
    return err
}
```

## Computer Objects

```go
type Computer struct {
    DN             string
    CN             string
    DNSHostName    string
    OperatingSystem string
    OSVersion      string
    LastLogon      time.Time
    Enabled        bool
}

func (c *Client) ListComputers(filter string) ([]*Computer, error) {
    if filter == "" {
        filter = "(objectClass=computer)"
    }

    result, err := c.conn.Search(&ldap.SearchRequest{
        BaseDN:     c.baseDN,
        Scope:      ldap.ScopeWholeSubtree,
        Filter:     filter,
        Attributes: []string{
            "dn", "cn", "dNSHostName",
            "operatingSystem", "operatingSystemVersion",
            "lastLogonTimestamp", "userAccountControl",
        },
    })
    if err != nil {
        return nil, err
    }

    computers := make([]*Computer, 0, len(result.Entries))
    for _, entry := range result.Entries {
        computers = append(computers, &Computer{
            DN:              entry.DN,
            CN:              entry.GetAttributeValue("cn"),
            DNSHostName:     entry.GetAttributeValue("dNSHostName"),
            OperatingSystem: entry.GetAttributeValue("operatingSystem"),
            OSVersion:       entry.GetAttributeValue("operatingSystemVersion"),
        })
    }

    return computers, nil
}

## Common Gotchas

### simple-ldap-go: host names and SkipConnectionCheck

Before v1.18.0, `simple-ldap-go`'s `isExampleServerName()` treated any server name containing `"localhost"`, `"example."`, `"test.com"` or one of about a dozen other substrings as a mock server. The client then skipped its connection check, cache, pool and metrics, also against a real directory on `localhost`. Some calls failed with `"connection to example server not available"`; others returned made-up data without an error (`FindUsers` in v1.17.0 returns 150 fabricated users), which reads like a real directory answer. On those versions, use `127.0.0.1`.

Since v1.18.0 the host name decides nothing: `ldap.New` dials the server to check it, unless `SkipConnectionCheck` is set, in which case the first directory operation is the first dial. A unit test that builds a client without a directory sets `SkipConnectionCheck: true` and points the client at an address that refuses at once, such as `ldap://127.0.0.1:1`; a made-up host name costs a DNS lookup on every directory call.

```go
// simple-ldap-go v1.18.0 and later: a client for a unit test, no directory
cfg := simpleldap.Config{
    Server:              "ldap://127.0.0.1:1", // refused at once
    BaseDN:              "dc=example,dc=com",
    SkipConnectionCheck: true,
}
```

### Reading Lock, Expiry and Policy Attributes

Code that decides from directory attributes whether an account is locked or a password expired gets these points wrong most often. For the lock state, use `AccountLockStateFor` from simple-ldap-go instead of your own evaluation. On OpenLDAP it reads the clock before its searches, so until lufox-digital/simple-ldap-go#316 is fixed it can report a temporary lock that ended during a slow search. Do not rely on `PasswordExpiryFor` for "never expires" on OpenLDAP until lufox-digital/simple-ldap-go#302 is fixed: it returns `PasswordNeverExpires` also when `pwdMaxAge` is hidden.

- **Attribute names ignore case.** A server may return `pwdaccountlockedtime`. go-ldap's `GetAttributeValue` compares the exact spelling and then returns `""`; use `GetEqualFoldAttributeValue` or `GetEqualFoldAttributeValues`.
- **A missing value is not proof that the value is unset.** An access rule can hide an attribute, and the entry then looks the same as one without it. Report "unknown" until absence is proven, never "not locked" or "never expires". On OpenLDAP, a base search on the entry with the filter `(!(attr=*))` proves absence: it matches only when this bind may search the attribute and the entry does not hold it. Do not use that proof on another server without testing it there. On Active Directory, report a missing `msDS-User-Account-Control-Computed` as unknown.
- **A context does not stop a bind.** `Conn.Bind` takes no context and waits until the server answers or the connection breaks. Call `conn.SetTimeout` before the bind. It limits the wait for the response, not a blocked write, and applies to every later request on that connection. Close the connection when a bind times out, because the server may still complete it.
- **A search ended by its context looks like an empty result.** `SearchAsync` ends when its context ends, but `Err()` is then nil. Check `ctx.Err()` after the loop, and treat an empty answer on a closing connection (`conn.IsClosing()`) as an error.
- **A DN can hold an escaped comma** (`CN=Doe\, Jane,OU=Users,DC=example,DC=com`). Do not split a DN on `,`: parse it with `ldap.ParseDN` and compare with `DN.EqualFold`.
- **Take the time after the read.** Read the clock when the attributes have arrived, not before the search. With an earlier clock, a slow search can report a lock that has already ended, or miss an expiry that has already passed.

### IPv6-Safe Host:Port Formatting

Use `net.JoinHostPort` instead of `fmt.Sprintf` for constructing address strings. `go vet` flags `fmt.Sprintf("%s:%d", host, port)` because it produces invalid addresses for IPv6 hosts (e.g., `::1:389` instead of `[::1]:389`).

```go
// BAD - Fails with IPv6 addresses, flagged by go vet
address := fmt.Sprintf("%s:%d", host, port)

// GOOD - Handles IPv4, IPv6, and hostnames correctly
address := net.JoinHostPort(host, strconv.Itoa(port))
```

## Testing LDAP with Testcontainers

### Servers that offer only static-RSA cipher suites

Since Go 1.22, `crypto/tls` leaves cipher suites with RSA key exchange (`TLS_RSA_WITH_*`) out of its default list. A directory server that offers only such a suite, as some eDirectory installations do, fails the handshake with `remote error: tls: handshake failure`. Naming the suite in `tls.Config.CipherSuites` enables it again for that one connection, which is narrower than the process-wide `GODEBUG=tlsrsakex=1`:

```go
tlsConfig := &tls.Config{
    ServerName:   host,
    MinVersion:   tls.VersionTLS12,
    MaxVersion:   tls.VersionTLS12, // CipherSuites has no effect on TLS 1.3
    CipherSuites: []uint16{tls.TLS_RSA_WITH_AES_256_GCM_SHA384},
}
```

- Resolve suite names from configuration through `tls.CipherSuites()` and `tls.InsecureCipherSuites()`. The RSA-key-exchange suites are in the second list, so a lookup in the first list alone rejects them.
- Reject the TLS 1.3 suite names, such as `TLS_AES_128_GCM_SHA256`, whose `SupportedVersions` holds only TLS 1.3. `tls.CipherSuites()` lists them, but `tls.Config.CipherSuites` has no effect on TLS 1.3, so accepting them would promise a restriction that does not hold.
- Reject a configuration in which no allowed TLS version supports a named suite, such as a minimum of TLS 1.3 with a TLS 1.2 suite. Each `tls.CipherSuite` value carries `SupportedVersions` for that check.
- Log a warning when a configured suite is in `tls.InsecureCipherSuites()`, because it gives no forward secrecy.
- gosec reports G402 on a `tls.Config` built from configuration. Put the `#nosec G402` comment, with its reason, on the line that gosec flags.

netresearch/ldap-manager#738 implements this as `LDAP_TLS_MIN_VERSION`, `LDAP_TLS_MAX_VERSION`, `LDAP_TLS_CIPHER_SUITES`, `LDAP_TLS_CA_FILE` and `LDAP_TLS_SERVER_NAME`.

### LDAP Lazy Binding Behavior

**Critical**: LDAP connections use **lazy binding**. The `Dial()` or `DialTLS()` call only establishes a TCP connection - authentication is not validated until the first LDAP operation.

```go
// Connection succeeds even with invalid credentials!
conn, err := ldap.Dial("tcp", "ldap.example.com:389")
if err != nil {
    // Only fails on network/DNS errors, NOT auth errors
}

// Auth is validated HERE, on first operation
err = conn.Bind("cn=admin,dc=example,dc=com", "wrong-password")
// NOW you get auth errors
```

### OpenLDAP Anonymous Reads

OpenLDAP allows anonymous read access by default. This affects health checks:

```go
// Health check using Search works WITHOUT authentication
func (c *Client) HealthCheck() error {
    _, err := c.conn.Search(&ldap.SearchRequest{
        BaseDN:     c.baseDN,
        Scope:      ldap.ScopeBaseObject,
        Filter:     "(objectClass=*)",
        Attributes: []string{"1.1"}, // Request no attributes
        SizeLimit:  1,
    })
    return err  // Works even without Bind!
}

// For true auth validation, use Bind explicitly
func (c *Client) ValidateCredentials() error {
    return c.conn.Bind(c.bindDN, c.bindPassword)
}
```

### Testcontainers Pattern for LDAP

Use ephemeral OpenLDAP containers for integration tests:

```go
//go:build integration

package ldap_test

import (
    "context"
    "testing"
    "time"

    "github.com/testcontainers/testcontainers-go"
    "github.com/testcontainers/testcontainers-go/wait"
)

func setupOpenLDAPContainer(t *testing.T) (host string, port int, cleanup func()) {
    ctx := context.Background()

    req := testcontainers.ContainerRequest{
        Image:        "osixia/openldap:2.6.15", // Pin version!
        ExposedPorts: []string{"389/tcp"},
        Env: map[string]string{
            // v2 listens on 3890/6360 unless OPENLDAP_URLS says otherwise.
            "OPENLDAP_URLS":                   "ldap://:389 ldapi:///",
            "OPENLDAP_BOOTSTRAP_ORGANIZATION": "Test Org",
            "OPENLDAP_BOOTSTRAP_SUFFIX":       "dc=example,dc=com",
            // Despite the name, a value without {SCHEME} prefix is stored as cleartext.
            "OPENLDAP_BOOTSTRAP_DATA_ROOT_PASSWORD_HASHED": "admin", // OK for ephemeral test container
        },
        WaitingFor: wait.ForAll(
            wait.ForLog("slapd starting").WithPollInterval(100*time.Millisecond),
            wait.ForListeningPort("389/tcp").WithPollInterval(100*time.Millisecond),
        ),
    }

    container, err := testcontainers.GenericContainer(ctx, testcontainers.GenericContainerRequest{
        ContainerRequest: req,
        Started:          true,
    })
    if err != nil {
        t.Fatalf("Failed to start container: %v", err)
    }

    mappedPort, _ := container.MappedPort(ctx, "389")
    hostIP, _ := container.Host(ctx)

    return hostIP, mappedPort.Int(), func() {
        container.Terminate(ctx)
    }
}

func TestLDAPIntegration(t *testing.T) {
    host, port, cleanup := setupOpenLDAPContainer(t)
    defer cleanup()

    client, err := NewClient(Config{
        Host:   host,
        Port:   port,
        BindDN: "cn=admin,dc=example,dc=com",
        BindPW: "admin",
        BaseDN: "dc=example,dc=com",
    })
    require.NoError(t, err)
    defer client.Close()

    // Test operations...
}
```

Wait for readiness with `WaitingFor` only, and add no `time.Sleep` after it: a fixed pause is paid once per container, not once per run. `slapd` logs `slapd starting` after the image has loaded its bootstrap data. In lufox-digital/simple-ldap-go a 5 s sleep and a 2 s poll interval in a suite that starts more than 100 containers made the CI job take 14.3 minutes; with the two wait strategies of the example, each polled every 100 ms, it takes 3.7 minutes (lufox-digital/simple-ldap-go#333).

### Count the logins of two versions

This shows what a change does to a real directory, for example after a refused
login. Start one OpenLDAP container, give the released and the changed version a
service account of its own, run both at the same time with the same requests,
and count the logins per account in the log. osixia/openldap 2.6.15 logs each
bind and its result by default:

```python
# count_binds.py <container>: result codes of the logins, per account
import collections, re, subprocess, sys

run = subprocess.run(
    ["docker", "logs", sys.argv[1]], capture_output=True, text=True, check=True
)
who, count = {}, collections.Counter()
for line in (run.stdout + run.stderr).splitlines():
    if m := re.search(r'conn=(\d+) op=(\d+) BIND dn="([^"]*)" method', line):
        who[m[1], m[2]] = m[3] or "(anonymous)"
    elif m := re.search(r"conn=(\d+) op=(\d+) RESULT tag=97 err=(\d+)", line):
        # pop: after a restart the server uses the same numbers again
        if dn := who.pop((m[1], m[2]), None):
            count[dn, f"err={m[3]}"] += 1
for key, n in sorted(count.items()):
    print(*key, n)
```

Count before and after the change of the password: the difference is the result.
Also stop and start the container once, because a recovery after an outage is a
different case than one after a refusal.

### CI Service Container Pattern (Without Testcontainers)

For CI environments where testcontainers are not available, use GitHub Actions service containers with a `skipIfNoLDAP` pattern:

```go
package web_test

import (
    "net"
    "strconv"
    "testing"
    "time"

    ldapv3 "github.com/go-ldap/ldap/v3"
)

const (
    ldapHost   = "127.0.0.1" // simple-ldap-go before v1.18.0 mocks any host named localhost
    ldapPort   = 1389
    ldapBaseDN = "dc=test,dc=local"
    ldapAdmin  = "cn=admin,dc=test,dc=local"
    ldapPass   = "admin"
)

// skipIfNoLDAP skips the test if the LDAP server is not reachable.
func skipIfNoLDAP(t *testing.T) {
    t.Helper()

    address := net.JoinHostPort(ldapHost, strconv.Itoa(ldapPort))
    conn, err := (&net.Dialer{Timeout: 2 * time.Second}).Dial("tcp", address)
    if err != nil {
        t.Skipf("LDAP server not available at %s: %v", address, err)
    }

    _ = conn.Close()
}

// seedLDAPData uses go-ldap/ldap/v3 directly to create test entries.
func seedLDAPData(t *testing.T) {
    t.Helper()

    address := net.JoinHostPort(ldapHost, strconv.Itoa(ldapPort))
    conn, err := ldapv3.DialURL("ldap://" + address)
    if err != nil {
        t.Fatalf("failed to connect to LDAP: %v", err)
    }
    defer func() { _ = conn.Close() }()

    if err := conn.Bind(ldapAdmin, ldapPass); err != nil {
        t.Fatalf("failed to bind: %v", err)
    }

    // Add OUs, users, groups as needed
    addReq := ldapv3.NewAddRequest("ou=users,"+ldapBaseDN, nil)
    addReq.Attribute("objectClass", []string{"organizationalUnit"})
    addReq.Attribute("ou", []string{"users"})

    if err := conn.Add(addReq); err != nil {
        // It's okay if the entry already exists on re-runs.
        if ldapErr, ok := err.(*ldapv3.Error); !ok || ldapErr.ResultCode != ldapv3.LDAPResultEntryAlreadyExists {
            t.Fatalf("failed to add seed data: %v", err)
        }
    }
}
```

GitHub Actions service container configuration:

```yaml
services:
  openldap:
    image: osixia/openldap:2.6.15
    ports:
      - 1389:389
    env:
      OPENLDAP_URLS: "ldap://:389 ldapi:///"
      OPENLDAP_BOOTSTRAP_ORGANIZATION: "Test Org"
      OPENLDAP_BOOTSTRAP_SUFFIX: "dc=test,dc=local"
      # Despite the name, a value without {SCHEME} prefix is stored as cleartext.
      OPENLDAP_BOOTSTRAP_DATA_ROOT_PASSWORD_HASHED: "admin"
```

**Key patterns:**
- With simple-ldap-go before v1.18.0, use `127.0.0.1`, not `localhost`: those versions treat `localhost` as a mock server (see "simple-ldap-go: host names and SkipConnectionCheck")
- Use `net.Dialer` (not `net.DialTimeout`) to satisfy the `noctx` linter
- Use `go-ldap/ldap/v3` directly for seeding test data (independent of app's LDAP library)
- Make handler assertions resilient: accept success OR error when LDAP session credentials may be stale
- Close connections with `defer func() { _ = conn.Close() }()` to satisfy `errcheck`

### osixia/openldap 2.x differs from 1.x

`osixia/openldap` 2.x (OpenLDAP 2.6) is a rewrite of the 1.x image, and Renovate offers it as a major update. The 1.x settings have no effect in 2.x: the netresearch/ldap-manager dev container restarted in a loop with them. The differences that a test setup meets:

- **Settings:** `LDAP_ORGANISATION`, `LDAP_DOMAIN`, `LDAP_ADMIN_PASSWORD` and `LDAP_BASE_DN` are gone. Use `OPENLDAP_BOOTSTRAP_ORGANIZATION` and `OPENLDAP_BOOTSTRAP_SUFFIX`.
- **Passwords:** the root, config and read-only passwords go into `OPENLDAP_BOOTSTRAP_DATA_ROOT_PASSWORD_HASHED`, `OPENLDAP_BOOTSTRAP_CONFIG_ROOT_PASSWORD_HASHED` and `OPENLDAP_BOOTSTRAP_DATA_READONLY_PASSWORD_HASHED`. Despite the names, each takes any `userPassword` value: a `{SSHA}` hash, or a value without `{SCHEME}` prefix, which slapd stores and compares as cleartext. Cleartext is fine for an ephemeral test container. Generate a hash with `docker run --rm --entrypoint "" osixia/openldap:2.6.15 slappasswd -s <password> -h {SSHA}`.
- **Ports:** slapd listens on 3890 and 6360 by default. `OPENLDAP_URLS="ldap://:389 ldaps://:636 ldapi:///"` restores 389 and 636.
- **Seed data:** LDIF files go into `/container/services/openldap-bootstrap/assets/ldif/data/custom/`. Bootstrap runs only into empty config and data directories (`/etc/openldap/slapd.d`, `/var/lib/openldap/openldap-data`), so a volume that holds 1.x data needs a new name.
- **TLS:** the image creates no certificate. With `OPENLDAP_BOOTSTRAP_TLS=true`, mount `tls.crt`, `tls.key` and `ca.crt` at `/container/services/openldap/assets/certs/`, readable by uid 911, which slapd runs as.
- **ACL changes:** the `ldapi:///` identity has no write access to `cn=config`. Bind as `cn=admin,cn=config` with the config password instead.
- **Modules, schemas, overlays:** with the default settings, `cn=module{0},cn=config` loads only `back_mdb.so` and `argon2.so`, no overlay is active (so `memberof` and `refint` are off), and the schemas are `core`, `cosine`, `inetorgperson` and `rfc2307bis`, not `nis`. Bootstrap switches change that: `OPENLDAP_BOOTSTRAP_MEMBEROF=true` loads `memberof.so` and adds the overlay to the data database, and the bootstrap scripts also read `OPENLDAP_BOOTSTRAP_PPOLICY`, `OPENLDAP_BOOTSTRAP_REFINT`, `OPENLDAP_BOOTSTRAP_SCHEMAS` and `OPENLDAP_BOOTSTRAP_MODULES`. Modules ship as `.so` without libtool `.la` files: a test that loads a module itself loads `ppolicy.so`, not `ppolicy.la`.
- **ppolicy:** since OpenLDAP 2.5 the `pwdPolicy` object class comes with the ppolicy module. Load the module before adding a policy entry; the other order fails with `objectClass: value #2 invalid per syntax`.
- **Readiness:** the log line `slapd starting` still marks a ready server.

netresearch/ldap-manager#741 is a complete migration of a Compose dev stack, testcontainers and e2e tests.

### Security Note: Test Credentials

Hardcoded credentials in testcontainer setup are acceptable because:
1. Containers are ephemeral (destroyed after test)
2. Run on isolated localhost ports
3. Contain no real data

**Never** use production credentials in tests. Always use dedicated test accounts with minimal permissions.
