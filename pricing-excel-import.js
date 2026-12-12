(function () {
  'use strict';

  const workerUrl = new URL('./pricing-excel-worker.js?v=1', document.currentScript.src);
  const fileLimit = 20 * 1024 * 1024;
  const timeout = 20000;

  let pending;

  function cancel() {
    pending?.abort();
    pending = undefined;
  }

  async function read(file) {
    cancel();
    if (!file || !/\.xlsx$/i.test(file.name) || !file.size || file.size > fileLimit) {
      throw new Error('Choose a non-empty .xlsx workbook up to 20 MB.');
    }
    const request = new AbortController();
    pending = request;
    const bytes = await file.arrayBuffer();
    request.signal.throwIfAborted();
    const model = await new Promise((resolve, reject) => {
      const worker = new Worker(workerUrl);
      const stop = () => finish(reject, request.signal.reason);
      const timer = setTimeout(() => finish(reject, new Error('Reading this workbook took too long. Split it into smaller files.')), timeout);
      function finish(done, value) {
        request.signal.removeEventListener('abort', stop);
        if (pending === request) pending = undefined;
        clearTimeout(timer);
        worker.terminate();
        done(value);
      }
      request.signal.addEventListener('abort', stop, {once: true});
      worker.onmessage = ({data}) => data.error ? finish(reject, new Error(data.error)) : finish(resolve, data.model);
      worker.onerror = () => finish(reject, new Error('The workbook reader could not start. Refresh the page and try again.'));
      worker.onmessageerror = () => finish(reject, new Error('The workbook data could not be imported.'));
      try {
        worker.postMessage(bytes, [bytes]);
      } catch (error) {
        finish(reject, error);
      }
    });
    const workbook = new ExcelJS.Workbook();
    workbook.model = model;
    return workbook;
  }

  window.PricingExcelImport = {read, cancel};
})();
