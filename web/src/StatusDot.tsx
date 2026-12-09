import type { SessionSummary } from '../../shared/types.ts';
import { STATUS_LABEL } from './format.ts';

export function StatusDot(props: { status: SessionSummary['status'] }) {
  return <span class={['dot', `dot-${props.status}`]} title={STATUS_LABEL[props.status]} aria-label={STATUS_LABEL[props.status]} />;
}
