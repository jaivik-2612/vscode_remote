# FairShare Privacy Policy

_Last updated: December 16, 2026_

FairShare is an educational calculator for stock-option fair values. It is
designed so that it does not need your data, and so it does not take any.

## Who we are

FairShare is published by Jaivik Patel, an individual developer. Questions
about this policy, or about privacy in the app, can be sent to the contact
address shown on the app's store listing, or raised as an issue on the
FairShare repository at https://github.com/jaivik-2612/vscode_remote.

## What we collect

Nothing. FairShare has no accounts, no sign-in, no analytics, no advertising
SDKs, and no tracking of any kind. We do not collect, transmit, sell, or
share any personal or sensitive user data, and we do not build profiles of
the people who use the app.

## What stays on your device

Everything you type — ticker searches, price histories you paste or import,
contract settings — is processed entirely on your device and is never
transmitted to us. We operate no servers and receive no telemetry. The
symbol directory and the interest-rate curves the app prices with are
bundled inside the app itself, so searching and typing send no request
anywhere. Fetching a price history is the one action that does reach the
network, and the next section says exactly what it sends and to whom.

## Network access

When you pick a ticker, the app asks a price-data provider for that listing's
recent daily closing prices. The request goes straight from your device to the
provider. It does not pass through us, and we have no server in the path: we
cannot see that you made it, and we receive nothing as a result of it.

There are two providers, chosen by where the listing trades:

- **TMX** (`app-money.tmx.com`) for Toronto and TSX Venture listings. No key
  and no setup; it is used automatically.
- **Alpha Vantage** (`www.alphavantage.co`) for every other exchange. This one
  requires an API key, and the key is **yours, not ours** — you create a free
  one and paste it in, and it is stored only on your device.

What each provider can see is what any website you visit can see: your IP
address, and in this case which ticker symbol you asked about. Their handling
of that is governed by their own privacy policies, not by this one. We are not
told about it either way.

Nothing else is sent. Your strike price, expiry, contract settings and any
price history you paste are never transmitted anywhere, to the providers or to
us. Only the ticker symbol leaves your device, and only when you select one.

A history already fetched today is reused from your device instead of being
requested again, so re-checking the same listing sends nothing at all.

If you would rather make no network request whatsoever, you do not have to:
every listing can still be filled in by hand using the Google Sheets method the
app shows you, and the calculator works identically either way.

## Data retention and deletion

Because nothing is collected, there is nothing for us to retain and nothing
for you to ask us to delete — we hold no record of you at all.

Three things are kept on your own device between sessions, and nowhere else:
your Alpha Vantage key if you added one, the price histories fetched today so
the same listing is not requested twice, and the provider's name for a symbol
you have already looked up. The price histories are replaced the next day and
at most a couple of dozen listings are held at a time. Clearing the app's site
data, or uninstalling it, removes all three completely; the Remove button
beside the key field clears the key and the stored symbol names on its own.
Everything else you enter lives only in the app while it is open.

## Security

All computation happens locally on your device, and your inputs never reach a
server we control — we run none. There is no account to be compromised and no
stored database of user data to breach.

Your Alpha Vantage key, if you add one, is held in your browser's local storage
on that device alone. It is sent only to Alpha Vantage, over HTTPS, as the
credential for your own requests; it is never sent to us and never shared with
any other party. You can delete it at any time with the Remove button beside
the key field, and uninstalling the app or clearing site data removes it too.
Because the key is yours, any usage recorded against it is yours as well.

Anything you choose to copy out of the app — into a spreadsheet, for example —
then falls under that other service's own protections.

## Third parties

No data is sold, shared, or disclosed by us to anyone, because we collect none
and operate no servers that could.

The two price-data providers named above are not recipients of data we hold or
pass on — your device contacts them directly, exactly as your browser contacts
any site you open. We have no business arrangement with either that involves
your information, we receive no reports about you from them, and we send them
nothing about you. There are no advertising networks, analytics services, or
tracking SDKs in the app at all.

## Children

FairShare is intended for adults and is not directed at children. It does
not knowingly collect information from anyone, including children.

## Changes

If a future version ever changes any of the above, this policy will be
updated first and the change described plainly in the app's release notes.
The date at the top of this page shows when it last changed.
