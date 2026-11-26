# NXC-I6 — Requirements Traceability Matrix (Part 1 of 3)

## I-6 Capability 1: Dual-party contract signing

| Requirement Source | Requirement | Implementation | Status | Gap |
|---|---|---|---|---|
| MOD-002 §4.2 | Contract state machine: DRAFT → PENDING_APPROVAL → ACTIVE → COMPLETED (via DeliveryConfirmed) | `contract-state-machine.ts` defines VALID_TRANSITIONS; `accept_and_finalize_contract` RPC creates tracking on second signature | Implemented | No distinct COMPLETED status persisted (only tracking COMPLETED) |
| MOD-002 §8 | ContractSigned event activates tracking obligation | `accept_and_finalize_contract` creates tracking record with status CREATED | Implemented | Event emission non-blocking per MOD-001 §8; no consumer listener guaranteed |
| MOD-002 §5.2 | Both parties must sign before contract becomes ACTIVE | `accept_and_finalize_contract` enforces shipper_accepted_at / transporter_accepted_at | Implemented | First signature only; second signature logic exists but no verification both signed before ACTIVE transition |
| MOD-002 §5.2 COMPLETED | Contract cannot reach COMPLETED until MOD-003 emits DeliveryConfirmed event | State machine: COMPLETED only from AMENDED/SUSPENDED/TERMINATED; actual trigger depends on MOD-003 event | Implemented — defective | No event listener bridge from MOD-003 DeliveryConfirmed to contract COMPLETED in code |

**G-1 / M-1:** Contract completion is defective — no distinct persisted state separate from tracking COMPLETED.

---
*Next: Part 2 covering capabilities 2-3.*