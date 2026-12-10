import type { FlorinMutations } from '@florin/core/types'
import type { PgDB } from '../client'
import {
  createAccountMutation,
  updateAccountMutation,
  deleteAccountMutation,
  setAccountArchivedMutation,
  reorderAccountsMutation,
  mergeAccountMutation,
  updateLoanSettingsMutation,
} from './accounts'
import {
  addTransactionMutation,
  addTransferMutation,
  linkAsInternalTransferMutation,
  updateTransactionCategoryMutation,
  updateTransactionMutation,
  softDeleteTransactionMutation,
  approveTransactionMutation,
  approveAllTransactionsMutation,
  bulkUpdateTransactionCategoryMutation,
  bulkApproveTransactionsMutation,
  bulkSoftDeleteTransactionsMutation,
} from './transactions'
import {
  createCategoryMutation,
  updateCategoryMutation,
  deleteCategoryMutation,
  createCategoryGroupMutation,
  updateCategoryGroupMutation,
  deleteCategoryGroupMutation,
  setCategoryLoanLinkMutation,
} from './categories'
import {
  setCategoryAssignedMutation,
  clearCategoryAssignedMutation,
  copyPreviousMonthBudgetsMutation,
} from './plan'
import {
  createRecurringRuleMutation,
  updateRecurringRuleMutation,
  deleteRecurringRuleMutation,
  materializeScheduledTransactions,
} from './recurring'
import { mergeBankTransactionMutation, dismissMergeSuggestionMutation } from './reconcile'
import {
  addHoldingMutation,
  updateHoldingMutation,
  deleteHoldingMutation,
  buyHoldingMutation,
} from './holdings'

// Re-export standalone functions for callers that need them directly
export { reconcileLoanMirrorsForCategory, recomputeAccountBalance, recomputeMarketValue } from './helpers'
export { applyHoldingQuoteMutation } from './holdings'
export {
  listTransactionsForAccountQuery,
  listLoanPaymentsForAccountQuery,
  autoLinkInternalTransfersMutation,
} from './transactions'
export { exportAllDataMutation } from './export'
export {
  importLedgerMutation,
  IMPORT_TABLES,
  type LedgerImportReport,
  type LedgerTables,
  type TableReport,
} from './import-ledger'
export { materializeScheduledTransactions } from './recurring'
export { findMergeCandidateId } from './reconcile'

/**
 * Build a FlorinMutations implementation backed by a PostgreSQL connection.
 */
export function createPgMutations(db: PgDB): FlorinMutations {
  return {
    // Accounts
    createAccount: (input) => createAccountMutation(db, input),
    updateAccount: (input) => updateAccountMutation(db, input),
    deleteAccount: (id, opts) => deleteAccountMutation(db, id, opts),
    setAccountArchived: (id, archived) => setAccountArchivedMutation(db, id, archived),
    reorderAccounts: (orderedIds) => reorderAccountsMutation(db, orderedIds),
    mergeAccount: (sourceId, targetId) => mergeAccountMutation(db, sourceId, targetId),
    updateLoanSettings: (input) => updateLoanSettingsMutation(db, input),

    // Transactions
    addTransaction: (input) => addTransactionMutation(db, input),
    addTransfer: (input) => addTransferMutation(db, input),
    linkAsInternalTransfer: (transactionId, counterpartAccountId) =>
      linkAsInternalTransferMutation(db, transactionId, counterpartAccountId),
    updateTransactionCategory: (transactionId, categoryId) =>
      updateTransactionCategoryMutation(db, transactionId, categoryId),
    updateTransaction: (transactionId, input) =>
      updateTransactionMutation(db, transactionId, input),
    softDeleteTransaction: (id) => softDeleteTransactionMutation(db, id),
    approveTransaction: (transactionId) => approveTransactionMutation(db, transactionId),
    approveAllTransactions: () => approveAllTransactionsMutation(db),
    bulkUpdateTransactionCategory: (ids, categoryId) =>
      bulkUpdateTransactionCategoryMutation(db, ids, categoryId),
    bulkApproveTransactions: (ids) => bulkApproveTransactionsMutation(db, ids),
    bulkSoftDeleteTransactions: (ids) => bulkSoftDeleteTransactionsMutation(db, ids),

    // Categories
    createCategory: (input) => createCategoryMutation(db, input),
    updateCategory: (input) => updateCategoryMutation(db, input),
    deleteCategory: (id) => deleteCategoryMutation(db, id),
    createCategoryGroup: (input) => createCategoryGroupMutation(db, input),
    updateCategoryGroup: (input) => updateCategoryGroupMutation(db, input),
    deleteCategoryGroup: (id) => deleteCategoryGroupMutation(db, id),
    setCategoryLoanLink: (categoryId, loanAccountId) =>
      setCategoryLoanLinkMutation(db, categoryId, loanAccountId),

    // Plan / budget
    setCategoryAssigned: (input) => setCategoryAssignedMutation(db, input),
    clearCategoryAssigned: (year, month, categoryId) =>
      clearCategoryAssignedMutation(db, year, month, categoryId),
    copyPreviousMonthBudgets: (year, month) =>
      copyPreviousMonthBudgetsMutation(db, year, month),

    // Recurring rules
    createRecurringRule: (input) => createRecurringRuleMutation(db, input),
    updateRecurringRule: (input) => updateRecurringRuleMutation(db, input),
    deleteRecurringRule: (id, opts) => deleteRecurringRuleMutation(db, id, opts),
    materializeScheduledTransactions: () => materializeScheduledTransactions(db),

    // Reconciliation
    mergeBankTransaction: (bankTxId, candidateTxId) =>
      mergeBankTransactionMutation(db, bankTxId, candidateTxId),
    dismissMergeSuggestion: (bankTxId) => dismissMergeSuggestionMutation(db, bankTxId),

    // Holdings / portfolio
    addHolding: (input) => addHoldingMutation(db, input),
    updateHolding: (id, input) => updateHoldingMutation(db, id, input),
    deleteHolding: (id) => deleteHoldingMutation(db, id),
    buyHolding: (input) => buyHoldingMutation(db, input),
  }
}
