/*
 * Copyright (C) by Klaas Freitag <freitag@kde.org>
 * Copyright (C) by Krzesimir Nowak <krzesimir@endocode.com>
 *
 * This program is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 2 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful, but
 * WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY
 * or FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License
 * for more details.
 */
#include "creds/httpcredentials.h"

#include "accessmanager.h"
#include "account.h"
#include "configfile.h"
#include "creds/credentialmanager.h"
#include "oauth.h"
#include "syncengine.h"

#include <QAuthenticator>
#include <QLoggingCategory>
#include <QNetworkInformation>
#include <QNetworkReply>

#include <chrono>

using namespace std::chrono_literals;

Q_LOGGING_CATEGORY(lcHttpCredentials, "sync.credentials.http", QtInfoMsg)

namespace {
constexpr int TokenRefreshMaxBackoffExponent = 4;
constexpr std::chrono::seconds TokenRefreshMaxTimeout = 5min;

auto refreshTokenKeyC()
{
    return QStringLiteral("http/oauthtoken");
}
}

namespace OCC {

std::chrono::seconds HttpCredentials::TokenRefreshDefaultTimeoutOneError =  30s;
std::chrono::milliseconds HttpCredentials::TokenExpiryCheckInterval = 30s;

class HttpCredentialsAccessManager : public AccessManager
{
    Q_OBJECT
public:
    HttpCredentialsAccessManager(const HttpCredentials *cred, QObject *parent = nullptr)
        : AccessManager(parent)
        , _cred(cred)
    {
    }

protected:
    QNetworkReply *createRequest(Operation op, const QNetworkRequest &request, QIODevice *outgoingData) override
    {
        QNetworkRequest req(request);
        if (!req.attribute(HttpCredentials::DontAddCredentialsAttribute).toBool()) {
            if (_cred && !_cred->_accessToken.isEmpty()) {
                req.setRawHeader("Authorization", "Bearer " + _cred->_accessToken.toUtf8());
            }
        }
        return AccessManager::createRequest(op, req, outgoingData);
    }

private:
    // The credentials object dies along with the account, while the QNAM might
    // outlive both.
    QPointer<const HttpCredentials> _cred;
};

HttpCredentials::HttpCredentials()
{
    _refreshRetryTimer.setSingleShot(true);
    connect(&_refreshRetryTimer, &QTimer::timeout, this, [this] { refreshAccessTokenInternal(_refreshRetryCount); });
    connect(&_expiryCheckTimer, &QTimer::timeout, this, &HttpCredentials::refreshBeforeExpiry);
    if (auto qni = QNetworkInformation::instance()) {
        connect(qni, &QNetworkInformation::reachabilityChanged, this, &HttpCredentials::slotReachabilityChanged);
        connect(qni, &QNetworkInformation::isBehindCaptivePortalChanged, this, &HttpCredentials::slotCaptivePortalChanged);
    }
}

HttpCredentials::HttpCredentials(const QString &accessToken)
    : HttpCredentials()
{
    _accessToken = accessToken;
    _ready = true;
}

AccessManager *HttpCredentials::createAM() const
{
    AccessManager *am = new HttpCredentialsAccessManager(this);

    connect(am, &QNetworkAccessManager::authenticationRequired,
        this, &HttpCredentials::slotAuthentication);

    return am;
}

bool HttpCredentials::ready() const
{
    return _ready;
}

void HttpCredentials::fetchFromKeychain()
{
    _wasFetched = true;

    if (!_ready && !_refreshToken.isEmpty()) {
        // This happens if the credentials are still loaded from the keychain, bur we are called
        // here because the auth is invalid, so this means we simply need to refresh the credentials
        refreshAccessToken();
        return;
    }

    if (_ready) {
        Q_EMIT fetched();
    } else {
        fetchFromKeychainHelper();
    }
}

void HttpCredentials::fetchFromKeychainHelper()
{
    auto job = _account->credentialManager()->get(refreshTokenKeyC());
    connect(job, &CredentialJob::finished, this, [job, this] {
        auto handleError = [job, this] {
            qCWarning(lcHttpCredentials) << u"Could not retrieve client password from keychain" << job->errorString();

            // we come here if the password is empty or any other keychain
            // error happend.

            _fetchErrorString = job->error() != QKeychain::EntryNotFound ? job->errorString() : QString();

            _accessToken.clear();
            _ready = false;
            Q_EMIT fetched();
        };
        if (job->error() != QKeychain::NoError) {
            handleError();
            return;
        }
        const auto data = job->data().toString();
        if (OC_ENSURE(!data.isEmpty())) {
            _refreshToken = data;
            refreshAccessToken();
        } else {
            handleError();
        }
    });
}

void HttpCredentials::checkCredentials(QNetworkReply *reply)
{
    // The function is called in order to determine whether we need to ask the user for a password
    // if we are using OAuth, we already started a refresh in slotAuthentication, at least in theory, ensure the auth is started.
    // If the refresh fails, we are going to Q_EMIT authenticationFailed ourselves
    if (reply->error() == QNetworkReply::AuthenticationRequiredError) {
        slotAuthentication(reply, nullptr);
    }
}

void HttpCredentials::slotAuthentication(QNetworkReply *reply, QAuthenticator *authenticator)
{
    qCDebug(lcHttpCredentials) << Q_FUNC_INFO << reply;
    if (!_ready)
        return;
    Q_UNUSED(authenticator)
    // Because of issue #4326, we need to set the login and password manually at every requests
    // Thus, if we reach this signal, those credentials were invalid and we terminate.
    qCWarning(lcHttpCredentials) << u"Stop request: Authentication failed for " << reply->url().toString() << reply->request().rawHeader("Original-Request-ID");

    if (!_oAuthJob || _proactiveRefresh) {
        qCInfo(lcHttpCredentials) << u"Refreshing token";
        refreshAccessToken();
    }
}

bool HttpCredentials::refreshAccessToken()
{
    return refreshAccessTokenInternal(0);
}

bool HttpCredentials::refreshAccessTokenInternal(int tokenRefreshRetriesCount)
{
    if (_refreshToken.isEmpty())
        return false;
    if (_oAuthJob) {
        if (_proactiveRefresh) {
            // Now someone depends on the result, so block the queue and retry on errors.
            _proactiveRefresh = false;
            Q_EMIT authenticationStarted();
        }
        return true;
    }

    _proactiveRefresh = false;
    Q_EMIT authenticationStarted();
    startRefreshJob(tokenRefreshRetriesCount);
    return true;
}

void HttpCredentials::startRefreshJob(int tokenRefreshRetriesCount)
{
    // don't touch _ready or the account state will start a new authentication
    // _ready = false;

    // parent with nam to ensure we reset when the nam is reset
    _oAuthJob = new AccountBasedOAuth(_account->sharedFromThis(), _account->accessManager());
    connect(_oAuthJob, &AccountBasedOAuth::refreshError, this, [tokenRefreshRetriesCount, this](QNetworkReply::NetworkError error, const QString &errorString) {
        _oAuthJob->deleteLater();

        if (_proactiveRefresh) {
            // The current token might still be valid, so neither block the account nor back off.
            // We try again with the next expiry check or once the server rejects the token.
            _proactiveRefresh = false;
            // the next rejected request has to be able to start a new refresh right away
            _oAuthJob.clear();
            qCInfo(lcHttpCredentials) << u"Failed to refresh the token before it expires:" << error << errorString;
            return;
        }

        const bool isBehindCaptivePortal = [] {
            if (const auto *qni = QNetworkInformation::instance()) {
                // according to the doc, reachability is not reliable
                return qni->isBehindCaptivePortal();
            }
            return false;
        }();
        // Only invalid_grant (see refreshFinished) logs out, anything else could be a temporarily unreachable server or idp.
        const int nextTry = isBehindCaptivePortal ? tokenRefreshRetriesCount : tokenRefreshRetriesCount + 1;
        const auto timeout =
            std::min(TokenRefreshDefaultTimeoutOneError * (1 << std::min(tokenRefreshRetriesCount, TokenRefreshMaxBackoffExponent)), TokenRefreshMaxTimeout);
        qCWarning(lcHttpCredentials) << u"Failed to refresh the token:" << error << errorString << u"retry" << nextTry << u"in" << timeout;
        _refreshRetryCount = nextTry;
        _refreshRetryTimer.start(timeout);
    });

    connect(
        _oAuthJob, &AccountBasedOAuth::refreshFinished, this, [this](const QString &accessToken, const QString &refreshToken, std::chrono::seconds expiresIn) {
            _oAuthJob->deleteLater();
            _proactiveRefresh = false;
            if (_refreshToken.isEmpty()) {
                qCInfo(lcHttpCredentials) << u"Ignoring token refresh result, the credentials were cleared in the meantime";
                return;
            }
            if (refreshToken.isEmpty()) {
                qCWarning(lcHttpCredentials) << u"The refresh token is no longer valid -> log out";
                forgetSensitiveData();
                Q_EMIT authenticationFailed();
                Q_EMIT fetched();
                return;
            }
            _refreshToken = refreshToken;
            if (!accessToken.isNull()) {
                _ready = true;
                _accessToken = accessToken;
                scheduleProactiveRefresh(expiresIn);
                persist();
            }
            Q_EMIT fetched();
        });
    _oAuthJob->refreshAuthentication(_refreshToken);
}

void HttpCredentials::scheduleProactiveRefresh(std::chrono::seconds expiresIn)
{
    if (expiresIn <= 0s) {
        // unknown lifetime, wait until the server rejects the token
        _expiryCheckTimer.stop();
        _refreshAt = {};
        return;
    }
    // Leave enough time for the refresh and for handing out the new token, but don't refresh short-lived tokens all the time.
    const std::chrono::milliseconds refreshIn = std::max<std::chrono::milliseconds>(expiresIn - 60s, std::chrono::milliseconds(expiresIn) / 2);
    _refreshAt = QDateTime::currentDateTimeUtc().addDuration(refreshIn);
    _expiryCheckTimer.start(TokenExpiryCheckInterval);
    qCDebug(lcHttpCredentials) << u"The access token expires in" << expiresIn << u"refreshing it in" << refreshIn;
}

void HttpCredentials::refreshBeforeExpiry()
{
    if (!_ready || _refreshToken.isEmpty() || !_refreshAt.isValid() || QDateTime::currentDateTimeUtc() < _refreshAt) {
        return;
    }
    if (_oAuthJob || _refreshRetryTimer.isActive()) {
        // already on it
        return;
    }
    qCInfo(lcHttpCredentials) << u"Refreshing token before it expires";
    _proactiveRefresh = true;
    startRefreshJob(0);
}

void HttpCredentials::retryRefreshNow()
{
    if (_refreshRetryTimer.isActive()) {
        qCInfo(lcHttpCredentials) << u"Network changed, retrying the token refresh now";
        _refreshRetryTimer.stop();
        refreshAccessTokenInternal(0);
    } else {
        refreshBeforeExpiry();
    }
}

void HttpCredentials::slotReachabilityChanged(QNetworkInformation::Reachability reachability)
{
    switch (reachability) {
    case QNetworkInformation::Reachability::Online:
        [[fallthrough]];
    case QNetworkInformation::Reachability::Site:
        [[fallthrough]];
    case QNetworkInformation::Reachability::Unknown:
        retryRefreshNow();
        break;
    case QNetworkInformation::Reachability::Disconnected:
        [[fallthrough]];
    case QNetworkInformation::Reachability::Local:
        break;
    }
}

void HttpCredentials::slotCaptivePortalChanged(bool behindCaptivePortal)
{
    if (!behindCaptivePortal) {
        retryRefreshNow();
    }
}

void HttpCredentials::invalidateToken()
{
    qCWarning(lcHttpCredentials) << u"Invalidating the credentials";

    if (!_accessToken.isEmpty()) {
        _previousPassword = _accessToken;
    }
    _accessToken = QString();
    _ready = false;
    _expiryCheckTimer.stop();
    _refreshAt = {};

    // clear the session cookie.
    _account->clearCookieJar();

    if (!_refreshToken.isEmpty()) {
        // Only invalidate the access_token (_password) but keep the _refreshToken in the keychain
        // (when coming from forgetSensitiveData, the _refreshToken is cleared)
        return;
    }

    _account->credentialManager()->clear(QStringLiteral("http"));
    // let QNAM forget about the password
    // This needs to be done later in the event loop because we might be called (directly or
    // indirectly) from QNetworkAccessManagerPrivate::authenticationRequired, which itself
    // is a called from a BlockingQueuedConnection from the Qt HTTP thread. And clearing the
    // cache needs to synchronize again with the HTTP thread.
    QTimer::singleShot(0, _account, &Account::clearAMCache);
}

void HttpCredentials::forgetSensitiveData()
{
    // need to be done before invalidateToken, so it actually deletes the refresh_token from the keychain
    _refreshToken.clear();
    _refreshRetryTimer.stop();

    invalidateToken();
    _previousPassword.clear();
}

void HttpCredentials::persist()
{
    // write secrets to the keychain
    // _refreshToken should only be empty when we are logged out...
    if (!_refreshToken.isEmpty()) {
        _account->credentialManager()->set(refreshTokenKeyC(), _refreshToken);
    }
}

} // namespace OCC

#include "httpcredentials.moc"
