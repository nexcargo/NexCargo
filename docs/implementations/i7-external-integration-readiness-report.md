# I-7 External Integration Readiness — Provider, Banking and Payment Channel Assessment

**Date:** 2026-12-08  
**Repository:** `G:\NexCargo\nexcargov2`  
**Branch:** `main`  
**Trusted Local Checkpoint:** `352e709` (`checkpoint(i7): preserve accepted essential financial operations (WS3)`)  
**Development Supabase Project:** `cvdggspiudmudbbdkjrc`  
**Mode:** Strictly Read-Only Research & Decision Support (`LIVE_PROVIDER_EXECUTION_AUTHORIZED = false`)

---

## 1. Executive Summary

NexCargo's internal financial engine (W1/W2/W3) is verified and ready for external integration, but **all six payment channels remain `SANDBOX_ONLY`** because no live provider credentials, acquiring agreements, or bank escrow contracts are provisioned.

To complete I-7 without unnecessary engineering, NexCargo should follow the business priority order:
1. **Priority 1 — Visa & Mastercard:** Onboard a single acquiring/PSP partner supporting both schemes in Mozambique (e.g., **Standard Bank Mozambique via Mastercard Payment Gateway Services (MPGS)** or a regional PSP/aggregator such as **DPO Group / PayGate** or **PaySuite**), enforcing 3-D Secure 2.0+ and hosted/tokenized checkout to minimize PCI DSS scope.
2. **Priority 2 — Bank Transfer & Bank Escrow Coordination:** Engage a tier-1 Mozambican corporate bank (**Millennium bim**, **Standard Bank Mozambique**, or **BCI**) for a formal Escrow / Custody Account Agreement, starting with **MT940 / CSV bank statement ingestion and controlled reconciliation** rather than waiting for bespoke real-time bank APIs.
3. **Priority 3 — Mobile Wallets:** Integrate **M-Pesa** first via Vodacom Mozambique's official developer portal (`developer.mpesa.vm.co.mz`), followed by **e-Mola** (Movitel SOAP USSD Push API) and **mKesh** (Tmcel corporate onboarding), or evaluate a local aggregator (e.g., PaySuite / Pay.co.mz) if direct telco onboarding timelines block launch.

---

## 2. Payment Channel Priority and Assessment

| Priority | Channel(s) | Current NexCargo Status | Primary Integration Path | Evidence Quality |
|---|---|---|---|---|
| **1** | Visa & Mastercard | `SANDBOX_ONLY` (`CARD`) | Acquiring bank (Standard Bank MPGS / Millennium bim) or PSP (DPO PayGate / PaySuite) | **Partially verified** (public product docs; commercial terms require direct onboarding) |
| **2** | Bank transfer & Escrow | `SANDBOX_ONLY` (`BANK_TRANSFER`) | Corporate Escrow Agreement + MT940/CSV statement ingestion | **Partially verified** (MT940 & corporate escrow confirmed; API/H2H terms require RM) |
| **3a** | M-Pesa | `SANDBOX_ONLY` (`MPESA`) | Vodacom Mozambique OpenAPI (`developer.mpesa.vm.co.mz`) | **Verified** (official portal & C2B/B2C/Reversal/Query specs public) |
| **3b** | e-Mola | `SANDBOX_ONLY` (`EMOLA`) | Movitel USSD Push SOAP API (or local aggregator) | **Partially verified** (SOAP/XML spec documented; WSDL/IPs require contract) |
| **3c** | mKesh | `SANDBOX_ONLY` (`MKESH`) | Tmcel / Carteira Móvel corporate onboarding (or local aggregator) | **Unavailable / Unverified** (no public developer portal; enterprise email/phone only) |

---

## 3. Visa / Mastercard Provider and Acquirer Comparison

| Candidate | Type | Schemes | Currencies | 3DS & PCI Scope | Sandbox / Docs | Key Trade-off |
|---|---|---|---|---|---|---|
| **Standard Bank Mozambique (MPGS)** | Acquiring Bank | Visa + Mastercard | MZN (settlement); card schemes | 3DS 2.0+; Hosted Checkout reduces PCI to SAQ-A | MPGS docs via bank RM | Direct bank acquiring; slower corporate onboarding |
| **Millennium bim** | Acquiring Bank | Visa + Mastercard | MZN | 3DS 2.0+ | Via Corporate Banking | Largest local footprint; bespoke integration |
| **DPO Group (PayGate)** | Regional PSP | Visa + Mastercard | Multi-currency (MZN/USD/ZAR) | 3DS; Hosted/Tokenized | Developer portal + sandbox | Faster API onboarding; aggregator fee layer |
| **PaySuite / NetShop** | Local Mozambican Gateway | Visa + Mastercard (+ local wallets) | MZN | 3DS 2.0+ | Local onboarding | Unified local checkout; requires due diligence on volume/SLA |

---

## 4. Bank Partner and Escrow Coordination Assessment

- **Candidates:** **Millennium bim**, **Standard Bank Mozambique**, **BCI**.
- **Escrow Reality:** Mozambican tier-1 banks do **not** offer self-service "escrow APIs." A dedicated escrow or controlled custody arrangement requires a **formal tripartite/corporate Escrow Agreement** drafted with the bank's Corporate Banking & Legal teams.
- **Recommended Initial Integration:**
  - **Inbound & Reconciliation:** Automated **MT940** (end-of-day SWIFT statement) or **CSV** export via Corporate Internet Banking / SFTP, ingested into NexCargo's existing `reconciliation-input-service.ts` and `reconciliation_exceptions` workflow.
  - **Outbound Settlement:** Approved settlement instructions (`settlement_requests`) executed via corporate banking batch/H2H or controlled operator release, with `bank_execution_reference` recorded only upon bank statement/webhook confirmation.

---

## 5. Separate Mobile Wallet Assessments

### 5.1 M-Pesa (Vodacom Mozambique)
- **Evidence Quality:** **Verified** (2026-12-08)
- **Official Portal:** `https://developer.mpesa.vm.co.mz/`
- **Capabilities:** C2B (sync/async), B2C (payouts/refunds), B2B, Reversal, Query Transaction Status.
- **Auth:** API Key + RSA Public Key encryption from portal.
- **Sandbox:** Available via self-service portal registration.

### 5.2 e-Mola (Movitel Mozambique)
- **Evidence Quality:** **Partially verified** (2026-12-08)
- **Protocol:** SOAP over HTTP/HTTPS (`gwOperation` XML envelopes) with asynchronous callback/webhook and `View Transaction Status` query.
- **Onboarding:** Requires **e-Mola Business** account + NUIT/commercial registration; WSDL, gateway IPs, and ports are issued post-contract.
- **Alternative:** Local REST aggregators (e.g., PaySuite, NetShop) if SOAP/corporate onboarding delays launch.

### 5.3 mKesh (Tmcel / Carteira Móvel)
- **Evidence Quality:** **Unavailable** (no public developer portal) (2026-12-08)
- **Onboarding:** Direct enterprise contact (`corporate@tmcel.mz`, `+258 21 351100`) with commercial registration and NUIT to obtain proprietary API specs and IP whitelisting.
- **Alternative:** Local aggregators (e.g., Pay.co.mz, Debito Pay) bundle mKesh alongside M-Pesa and e-Mola.

---

## 6. Official Documentation and Evidence Links

- **Vodacom M-Pesa Mozambique Developer Portal:** `https://developer.mpesa.vm.co.mz/`
- **Standard Bank Mozambique:** `https://www.standardbank.co.mz/`
- **Millennium bim:** `https://www.millenniumbim.co.mz/`
- **BCI:** `https://www.bci.co.mz/`
- **Tmcel (mKesh):** `https://www.tmcel.mz/`
- **PaySuite:** `https://paysuite.co.mz/` | **NetShop:** `https://netshop.co.mz/` | **Pay.co.mz:** `https://pay.co.mz/`

---

## 7. Commercial and Onboarding Requirements

All channels in Mozambique require formal corporate KYC:
- Commercial registration (*Certidão Comercial*), **NUIT** (Tax ID), company bank account, beneficial ownership / director IDs, and signed merchant/escrow agreements.
- **Unresolved commercial figures (must be requested from providers):** MDR / transaction fees, settlement timing (T+1/T+2), minimum monthly volumes, chargeback dispute fees, and refund reversal fees.

---

## 8. Technical Integration Requirements

- **Card (Visa/Mastercard):** Hosted Checkout / 3DS 2.0+ tokenization (SAQ-A), idempotent payment intent mapping, webhook signature verification, capture/refund/chargeback callbacks.
- **Bank Transfer:** Unique payment reference per escrow/intent, MT940/CSV statement parser, `bank_execution_reference` binding.
- **Mobile Wallets:** Provider-specific adapters (`MpesaAdapter`, `EmolaAdapter`, `MkeshAdapter`) behind `PaymentProviderAdapter`, with status-query polling fallback for USSD/async timeouts.

---

## 9. Compatibility with Existing NexCargo Architecture

NexCargo's `PaymentProviderAdapter` (`web/src/infrastructure/payment-providers/provider-interface.ts`) already defines `initiatePayment`, `queryPayment`, `processRefund`, and `executeSettlement`, and `webhook-verification.ts` supports per-provider `WEBHOOK_SECRET_<PROVIDER>` secrets. **No architectural redesign is required**—only concrete adapter implementations per onboarded provider.

---

## 10. Recommended Integration Sequence

1. **Phase A (Card + Bank Foundation):** Initiate commercial onboarding with **Standard Bank Mozambique (MPGS)** or **DPO PayGate** for Visa/Mastercard, and **Millennium bim / Standard Bank** for the Corporate Escrow Account + MT940 feed.
2. **Phase B (M-Pesa):** Register on `developer.mpesa.vm.co.mz` and build/verify `MpesaAdapter` in sandbox.
3. **Phase C (e-Mola & mKesh):** Complete Movitel/Tmcel enterprise onboarding (or select a single local aggregator for e-Mola/mKesh).
4. **Phase D (Scheduler & Live Activation):** Configure `POST /api/financial-operations` cron and flip `LIVE_PROVIDER_EXECUTION_AUTHORIZED` only per verified channel.

---

## 11. LA Decision Register

| ID | Decision | Options | Recommendation |
|---|---|---|---|
| **DEC-EXT-01** | Visa/Mastercard partner | Standard Bank MPGS vs. DPO PayGate vs. PaySuite | Engage Standard Bank MPGS + DPO PayGate in parallel; select based on commercial terms & onboarding speed |
| **DEC-EXT-02** | Bank escrow partner | Millennium bim vs. Standard Bank vs. BCI | Request formal Escrow Agreement + MT940/SFTP specs from Millennium bim & Standard Bank |
| **DEC-EXT-03** | Mobile wallet strategy | Direct telco APIs vs. Local aggregator | Direct for M-Pesa (`developer.mpesa.vm.co.mz`); evaluate direct vs. aggregator for e-Mola & mKesh |

---

## 12. External Dependencies and Unresolved Questions

- Exact MDR, settlement T+N, and chargeback fees for Visa/Mastercard acquirers.
- Bank escrow account legal structure and MT940/SFTP delivery SLA.
- Movitel e-Mola WSDL/IP whitelist and Tmcel mKesh API specification.

---

## 13. Updated Six-Channel Readiness Matrix

| Channel | Provider | Classification | External Blocker |
|---|---|---|---|
| M-Pesa | `MPESA` | `SANDBOX_ONLY` | Portal registration & live credentials |
| e-Mola | `EMOLA` | `SANDBOX_ONLY` | Movitel Business contract & WSDL |
| mKesh | `MKESH` | `SANDBOX_ONLY` | Tmcel enterprise onboarding & API spec |
| Bank transfer | `BANK_TRANSFER` | `SANDBOX_ONLY` | Corporate Escrow Agreement & MT940 feed |
| Visa | `CARD` | `SANDBOX_ONLY` | Acquirer/PSP onboarding & 3DS/PCI SAQ-A |
| Mastercard | `CARD` | `SANDBOX_ONLY` | Acquirer/PSP onboarding & 3DS/PCI SAQ-A |

---

## 14. Recommended Next Implementation Workstream

**I-7 Workstream 4 — External Provider Onboarding & Sandbox-to-Live Adapters:**
1. Complete commercial/KYC onboarding for Priority 1 (Visa/Mastercard) and Priority 2 (Bank Escrow + MT940).
2. Implement `MpesaAdapter` against `developer.mpesa.vm.co.mz` sandbox.
3. Add a lightweight MT940/CSV bank statement ingestion endpoint feeding `reconciliation-input-service.ts`.
4. Configure a scheduled trigger for `POST /api/financial-operations`.
