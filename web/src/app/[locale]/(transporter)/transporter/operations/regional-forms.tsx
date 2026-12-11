// NexCargo I-8 Stage E WP-7 - minimal corridor and border-observation forms.
// Both forms call the WP-7 API routes, which re-check shipment ownership and refus
// to fabricate a crossing: the border event must already exist from the GPS
// geofence pipeline. No customs or legal approval is performed here.

'use client';

import { useState } from 'react';
import { useTranslations } from 'next-intl';
import { Button, Select } from '@/shared/ui';
import { callMarketplaceApi } from '../../marketplace-api';
import { Outcome, inputClass, labelClass, useMutation } from '../../form-mutation';

export function CorridorAssignForm({
  shipmentId,
  corridors,
  currentCorridorId,
}: {
  shipmentId: string;
  corridors: { corridorId: string; label: string }[];
  currentCorridorId: string | undefined;
}) {
  const t = useTranslations('TransporterDashboard');
  const { busy, error, done, run } = useMutation();
  const [corridorId, setCorridorId] = useState(currentCorridorId ?? corridors[0]?.corridorId ?? '');

  if (corridors.length === 0) {
    return <p className="text-sm text-zinc-600 dark:text-zinc-400">{t('operation_no_corridor')}</p>;
  }

  return (
    <form
      className="space-y-3"
      noValidate
      onSubmit={(event) => {
        event.preventDefault();
        if (busy || !corridorId) return;
        void run(
          () =>
            callMarketplaceApi(`/api/logistics/${shipmentId}/corridor`, 'POST', {
              corridorId,
              method: 'USER_CONFIRMED',
            }),
          t('operation_corridor_assigned'),
        );
      }}
    >
      <div>
        <label className={labelClass} htmlFor="operation-corridor">
          {t('field_corridor')}
        </label>
        <Select
          id="operation-corridor"
          className={inputClass}
          value={corridorId}
          onChange={(event) => setCorridorId(event.target.value)}
        >
          {corridors.map((corridor) => (
            <option key={corridor.corridorId} value={corridor.corridorId}>
              {corridor.label}
            </option>
          ))}
        </Select>
      </div>
      <Outcome error={error} done={done} />
      <Button type="submit" size="sm" isLoading={busy}>
        {t('operation_corridor_assign')}
      </Button>
    </form>
  );
}

const VALIDATION_STATUSES = ['PENDING', 'VALIDATED', 'COMPLETED', 'DELAYED'] as const;
const CLEARANCE_STATUSES = ['PENDING', 'PRE_CLEARED', 'CLEARED', 'HELD'] as const;

export function BorderObservationForm({ borderEventId }: { borderEventId: string }) {
  const t = useTranslations('TransporterDashboard');
  const { busy, error, done, run } = useMutation();
  const [validationStatus, setValidationStatus] = useState('VALIDATED');
  const [clearanceStatus, setClearanceStatus] = useState('PENDING');
  const [delayMinutes, setDelayMinutes] = useState('0');

  return (
    <form
      className="mt-2 grid grid-cols-1 gap-2 sm:grid-cols-4"
      noValidate
      onSubmit={(event) => {
        event.preventDefault();
        if (busy) return;
        void run(
          () =>
            callMarketplaceApi(`/api/logistics/border-events/${borderEventId}`, 'PATCH', {
              validationStatus,
              clearanceStatus,
              delayMinutes: Number(delayMinutes) || 0,
            }),
          t('operation_border_recorded'),
        );
      }}
    >
      <div>
        <label className={labelClass} htmlFor={`validation-${borderEventId}`}>
          {t('field_validation_status')}
        </label>
        <Select
          id={`validation-${borderEventId}`}
          className={inputClass}
          value={validationStatus}
          onChange={(event) => setValidationStatus(event.target.value)}
        >
          {VALIDATION_STATUSES.map((status) => (
            <option key={status} value={status}>{status}</option>
          ))}
        </Select>
      </div>
      <div>
        <label className={labelClass} htmlFor={`clearance-${borderEventId}`}>
          {t('field_clearance_status')}
        </label>
        <Select
          id={`clearance-${borderEventId}`}
          className={inputClass}
          value={clearanceStatus}
          onChange={(event) => setClearanceStatus(event.target.value)}
        >
          {CLEARANCE_STATUSES.map((status) => (
            <option key={status} value={status}>{status}</option>
          ))}
        </Select>
      </div>
      <div>
        <label className={labelClass} htmlFor={`delay-${borderEventId}`}>
          {t('field_delay_minutes')}
        </label>
        <input
          id={`delay-${borderEventId}`}
          className={inputClass}
          type="number"
          min={0}
          value={delayMinutes}
          onChange={(event) => setDelayMinutes(event.target.value)}
        />
      </div>
      <div className="flex items-end">
        <Button type="submit" size="sm" isLoading={busy}>
          {t('operation_border_record')}
        </Button>
      </div>
      <div className="sm:col-span-4">
        <Outcome error={error} done={done} />
      </div>
    </form>
  );
}
