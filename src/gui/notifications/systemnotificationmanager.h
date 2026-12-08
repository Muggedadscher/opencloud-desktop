// SPDX-License-Identifier: GPL-2.0-or-later
// SPDX-FileCopyrightText: 2025 Hannah von Reth <h.vonreth@opencloud.eu>

#pragma once

#include "gui/notifications/systemnotification.h"
#include "gui/opencloudguilib.h"


#include <QMap>
#include <QObject>

namespace OCC {
class SystemNotificationBackend;

class OPENCLOUD_GUI_EXPORT SystemNotificationManager : public QObject
{
    Q_OBJECT
public:
    SystemNotificationManager(QObject *parent);

    /**
     * Returns a SystemNotifcaion or null
     */
    SystemNotification *notify(SystemNotificationRequest &&notification);

Q_SIGNALS:
    void notificationFinished(SystemNotification *notification, SystemNotification::Result result);

    /**
     * A notification we no longer track was clicked.
     * This can be the case when a notification in the action center is clicked, that is already timed out.
     */
    void unknownNotificationClicked();

private:
    /**
     *
     * Returns an active notification or null
     */
    SystemNotification *activeNotification(quint64 id);

    SystemNotificationBackend *_backend = nullptr;
    QMap<quint64, SystemNotification *> _activeNotifications;
    friend class SystemNotificationBackend;
};
}
