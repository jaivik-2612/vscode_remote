// SPDX-License-Identifier: GPL-3.0-or-later
package org.antumbra.welcome

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.widget.RemoteViews
import kotlin.concurrent.thread

/**
 * UI5: Tor's state on the home screen, where Lawnchair's At a Glance was.
 *
 * One line, from the same status page Welcome's status screen reads
 * ([StatusPage], display only): connected, connecting and how far,
 * Tor's own complaint, off (a session without Internet) or not known.
 * A tap opens the status screen. It is refreshed when the launcher asks
 * (at most every 30 minutes, Android's floor), when it is tapped, and
 * when the module says Tor's state changed ([ACTION_REFRESH], an explicit
 * broadcast from root; anyone may send it, and all it does is read the
 * page again).
 */
class TorWidget : AppWidgetProvider() {

    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) = refresh(context)

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == ACTION_REFRESH) refresh(context) else super.onReceive(context, intent)
    }

    private fun refresh(context: Context) {
        val pending = goAsync()
        val app = context.applicationContext
        thread(name = "antumbra-tor-widget") {
            try {
                show(app, look(StatusPage.fetch()))
            } finally {
                pending.finish()
            }
        }
    }

    enum class State { CONNECTED, CONNECTING, OFF, PROBLEM, UNKNOWN }

    data class Look(val state: State, val percent: Int? = null)

    companion object {
        /** The module's explicit broadcast when Tor's state changed. */
        const val ACTION_REFRESH = "org.antumbra.welcome.action.TOR_STATUS"

        /** What the widget says, from the status page. */
        fun look(status: AddOnStatus): Look {
            val m = status.module ?: return Look(State.UNKNOWN)
            if (m.torError != null) return Look(State.PROBLEM)
            if (m.torNetworkEnabled == false) return Look(State.OFF)
            val p = m.torBootstrap ?: return Look(State.UNKNOWN)
            return if (p >= 100) Look(State.CONNECTED) else Look(State.CONNECTING, p)
        }

        fun show(context: Context, look: Look) {
            val manager = AppWidgetManager.getInstance(context)
            val ids = manager.getAppWidgetIds(ComponentName(context, TorWidget::class.java))
            if (ids.isEmpty()) return
            val views = RemoteViews(context.packageName, R.layout.tor_widget)
            views.setTextViewText(R.id.tor_widget_title, title(context, look))
            views.setTextColor(R.id.tor_widget_dot, context.getColor(dotColor(look.state)))
            views.setTextViewText(R.id.tor_widget_detail, context.getString(R.string.widget_tor_detail))
            val open = Intent(context, StatusActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            views.setOnClickPendingIntent(
                R.id.tor_widget_root,
                PendingIntent.getActivity(context, 0, open, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT),
            )
            manager.updateAppWidget(ids, views)
        }

        fun title(context: Context, look: Look): String = when (look.state) {
            State.CONNECTED -> context.getString(R.string.widget_tor_connected)
            State.CONNECTING -> context.getString(R.string.widget_tor_connecting, look.percent ?: 0)
            State.OFF -> context.getString(R.string.widget_tor_off)
            State.PROBLEM -> context.getString(R.string.widget_tor_problem)
            State.UNKNOWN -> context.getString(R.string.widget_tor_unknown)
        }

        fun dotColor(state: State): Int = when (state) {
            State.CONNECTED -> R.color.widget_tor_connected
            State.CONNECTING -> R.color.widget_tor_connecting
            State.PROBLEM -> R.color.widget_tor_problem
            State.OFF, State.UNKNOWN -> R.color.widget_tor_idle
        }
    }
}
