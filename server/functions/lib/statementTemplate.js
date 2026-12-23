'use strict';

// Built-in monthly statement template. Statements always use this; nothing is fetched.
const STATEMENT_TEMPLATE = `<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Monthly Statement</title>
    <style>
        /* Dark theme matching McDuck Bank app */
        body {
            font-family: Arial, sans-serif;
            margin: 20px;
            background-color: #141416;
            color: #FFFFFF;
        }
        .statement-container {
            max-width: 900px;
            margin: auto;
            background-color: #252533;
            padding: 20px;
            border-radius: 8px;
        }
        .header {
            text-align: center;
            margin-bottom: 40px;
        }
        .header h1 {
            margin: 0;
            color: #FFFFFF;
            border-bottom: 4px solid #FFC700;
            display: inline-block;
            padding-bottom: 8px;
        }
        .header p {
            color: #CCCCCC;
            margin-top: 8px;
        }
        .account-info {
            width: 100%;
            margin-bottom: 20px;
            border-collapse: collapse;
        }
        .account-info td {
            padding: 8px;
            color: #CCCCCC;
        }
        .snapshot {
            display: flex;
            gap: 20px;
            margin-bottom: 30px;
        }
        .card {
            flex: 1;
            background-color: #1E1E2E;
            border-radius: 8px;
            padding: 20px;
            text-align: center;
        }
        .card-label {
            font-size: 0.9em;
            color: #CCCCCC;
            margin-bottom: 8px;
        }
        .card-value {
            font-size: 1.5em;
            font-weight: bold;
        }
        .card-balance .card-value { color: #FFC700; }
        .card-deposits .card-value { color: #4CAF50; }
        .card-withdrawals .card-value { color: #E57373; }
        .card-interest .card-value { color: #64B5F6; }
        .card-rate .card-value { color: #CE93D8; }
        .card-pending .card-value { color: #FFC700; }
        .transaction-table {
            width: 100%;
            border-collapse: collapse;
        }
        .transaction-table th, .transaction-table td {
            padding: 12px 8px;
            border-bottom: 1px solid #3A3A4E;
        }
        .transaction-table th {
            color: #FFFFFF;
            text-align: left;
        }
        .transaction-table td {
            color: #CCCCCC;
            vertical-align: middle;
        }
        .transaction-table tbody tr:hover td {
            background-color: #1E1E2E;
        }
        .type-pill {
            display: inline-block;
            padding: 4px 10px;
            border: 1px solid;
            border-radius: 16px;
            font-size: 0.9em;
        }
        .type-deposit {
            color: #4CAF50;
            border-color: #4CAF50;
        }
        .type-withdrawal {
            color: #E57373;
            border-color: #E57373;
        }
        .amount-positive {
            color: #4CAF50;
        }
        .amount-negative {
            color: #E57373;
        }
        /* Account Info Grid Styles */
        .info-grid {
            display: grid;
            grid-template-columns: repeat(auto-fill, minmax(200px, 1fr));
            gap: 20px;
            margin-bottom: 30px;
        }
        .info-card {
            background-color: #1E1E2E;
            border-radius: 8px;
            padding: 16px;
            text-align: left;
        }
        .info-label {
            font-size: 0.85em;
            color: #CCCCCC;
            margin-bottom: 4px;
        }
        .info-value {
            font-size: 1.1em;
            color: #FFFFFF;
            font-weight: 500;
        }
    </style>
</head>
<body>
    <div class="statement-container">
        <div class="header">
            <h1>Account Monthly Statement</h1>
            <p>Statement Period: {{statementPeriod}}</p>
        </div>
        <div class="account-info">
            <div class="info-grid">
                <div class="info-card"><div class="info-label">Account Holder</div><div class="info-value">{{name}}</div></div>
                <div class="info-card"><div class="info-label">Account Number</div><div class="info-value">{{accountNumber}}</div></div>
                <div class="info-card"><div class="info-label">Account Type</div><div class="info-value">{{accountType}}</div></div>
                <div class="info-card"><div class="info-label">Statement Date</div><div class="info-value">{{date}}</div></div>
            </div>
        </div>
        <div class="snapshot">
            <div class="card card-balance">
                <div class="card-label">Closing Balance</div>
                <div class="card-value">{{balance}}</div>
            </div>
            <div class="card card-deposits">
                <div class="card-label">Total Deposits</div>
                <div class="card-value">{{totalDeposits}}</div>
            </div>
            <div class="card card-withdrawals">
                <div class="card-label">Total Withdrawals</div>
                <div class="card-value">{{totalWithdrawals}}</div>
            </div>
            <div class="card card-interest">
                <div class="card-label">Interest Paid</div>
                <div class="card-value">{{interest}}</div>
            </div>
            {{interestRateCard}}
            <div class="card card-pending">
                <div class="card-label">Pending Withdrawal</div>
                <div class="card-value">{{pendingWithdrawals}}</div>
            </div>
        </div>
        <table class="transaction-table">
            <thead>
                <tr>
                    <th>Date</th>
                    <th>Type</th>
                    <th>Amount</th>
                    <th>Description</th>
                </tr>
            </thead>
            <tbody>
                {{transactionRows}}
            </tbody>
        </table>
    </div>
</body>
</html>`;

function escapeHtml(value) {
  if (value === null || value === undefined) return '';
  return String(value)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

// One pass over the template. The replacer's return value is used literally, so
// `$&` in a value is not special and a `{{key}}` inside a value is never re-scanned.
function applyTemplate(template, values) {
  return String(template).replace(/\{\{\s*([\w.-]+)\s*\}\}/g, (match, key) => (
    Object.prototype.hasOwnProperty.call(values, key) && values[key] !== null && values[key] !== undefined
      ? String(values[key])
      : ''
  ));
}

module.exports = { STATEMENT_TEMPLATE, escapeHtml, applyTemplate };
