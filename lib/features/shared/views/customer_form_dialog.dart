import 'dart:async';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:image_picker/image_picker.dart';
import 'package:pos_app/core/utils/formatters.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:latlong2/latlong.dart';

import '../../../core/api_client.dart';
import '../../../core/components/app_text_field.dart';
import '../../../core/components/app_button.dart';
import '../../../core/components/app_card.dart';
import '../../../core/components/app_snackbar.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/app_text_styles.dart';
import '../../admin/views/providers/reports_provider.dart';
import '../models/customer.dart';
import '../../auth/providers/auth_provider.dart';
import '../../products/providers/categories_provider.dart';
import '../providers/customer_provider.dart';
import '../providers/route_provider.dart';
import '../../salesman/providers/salesman_dashboard_provider.dart';
import 'map_picker_dialog.dart';
import 'customer_qr_dialog.dart';

class CustomerFormDialog extends ConsumerStatefulWidget {
  final Customer? customer;

  const CustomerFormDialog({super.key, this.customer});

  @override
  ConsumerState<CustomerFormDialog> createState() => _CustomerFormDialogState();
}

class _CustomerFormDialogState extends ConsumerState<CustomerFormDialog> {
  final _formKey = GlobalKey<FormState>();
  final _paymentFormKey = GlobalKey<FormState>();
  final ImagePicker _imagePicker = ImagePicker();
  late final CustomerActions _customerActions;
  String? _initialImageUrl;
  final Set<String> _sessionUploadedUrls = {};
  bool _didSaveSuccessfully = false;
  bool _isUploadingImage = false;
  Uint8List? _localImagePreviewBytes;
  bool _isLoading = false;
  bool _isPaying = false;
  String? _nameError;
  String? _phoneError;
  String? _routeError;
  String? _loginCodeError;

  late TextEditingController _nameController;
  late TextEditingController _customerNameController;
  late TextEditingController _phoneController;
  late TextEditingController _addressController;
  late TextEditingController _imageUrlController;
  late TextEditingController _initialDebtController;
  late TextEditingController _loginCodeController;

  late TextEditingController _paymentAmountController;
  late TextEditingController _paymentNotesController;

  String _priceType = 'N3';
  int? _routeId;
  bool _isRouteInitialized = false;
  double? _latitude;
  double? _longitude;
  bool _canLogin = false;
  List<int> _allowedCategoryIds = [];

  String? _ledgerEntryType;
  DateTime? _ledgerStartDate;
  DateTime? _ledgerEndDate;
  Map<String, dynamic> _ledgerFilters = {};

  @override
  void initState() {
    super.initState();
    _customerActions = ref.read(customerActionsProvider);
    _initialImageUrl = widget.customer?.imageUrl?.trim();
    if (widget.customer != null) {
      _ledgerFilters = {'customer_id': widget.customer!.id.toString()};
    }
    _nameController = TextEditingController(text: widget.customer?.name);
    _customerNameController = TextEditingController(text: widget.customer?.customerName);
    _phoneController = TextEditingController(text: widget.customer?.phone);
    _addressController = TextEditingController(text: widget.customer?.address);
    _imageUrlController = TextEditingController(
      text: widget.customer?.imageUrl,
    );
    _imageUrlController.addListener(() {
      if (mounted) setState(() {});
    });
    _initialDebtController = TextEditingController();
    _priceType = widget.customer?.priceType ?? 'N3';
    _routeId = widget.customer?.routeId;
    _isRouteInitialized = widget.customer != null;
    _latitude = widget.customer?.latitude;
    _longitude = widget.customer?.longitude;
    _canLogin = widget.customer?.canLogin ?? false;
    _loginCodeController = TextEditingController(
      text: widget.customer?.loginCode ?? '',
    );
    _allowedCategoryIds = List<int>.from(
      widget.customer?.allowedCategoryIds ?? const [],
    );

    _paymentAmountController = TextEditingController();
    _paymentNotesController = TextEditingController();
  }

  @override
  void dispose() {
    _nameController.dispose();
    _customerNameController.dispose();
    _phoneController.dispose();
    _addressController.dispose();
    _imageUrlController.dispose();
    _initialDebtController.dispose();
    _loginCodeController.dispose();
    _paymentAmountController.dispose();
    _paymentNotesController.dispose();
    if (!_didSaveSuccessfully && _sessionUploadedUrls.isNotEmpty) {
      for (final tempUrl in _sessionUploadedUrls) {
        if (tempUrl != _initialImageUrl) {
          unawaited(_customerActions.deleteUnusedCustomerImage(tempUrl));
        }
      }
      _sessionUploadedUrls.clear();
    }
    super.dispose();
  }

  bool _isValidImageUrl(String url) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    return uri != null && (uri.scheme == 'http' || uri.scheme == 'https');
  }

  Future<void> _pickAndUploadImage(ImageSource source) async {
    if (_isUploadingImage) return;
    try {
      final XFile? picked = await _imagePicker.pickImage(
        source: source,
        maxWidth: 1600,
        maxHeight: 1600,
        imageQuality: 85,
      );
      if (picked == null || !mounted) return;

      final bytes = await picked.readAsBytes();
      if (!mounted) return;

      if (bytes.isEmpty) {
        AppSnackbar.error(context, 'فایلی وێنەکە بەتاڵە.');
        return;
      }

      const maxBytes = 5 * 1024 * 1024;
      if (bytes.length > maxBytes) {
        AppSnackbar.error(context, 'قەبارەی وێنە نابێت لە 5 مێگابایت زیاتر بێت.');
        return;
      }

      final allowedExtensions = {'jpg', 'jpeg', 'png', 'webp', 'gif'};
      final rawName = picked.name.trim();
      final ext =
          rawName.contains('.') ? rawName.split('.').last.toLowerCase() : '';
      if (ext.isNotEmpty && !allowedExtensions.contains(ext)) {
        AppSnackbar.error(
          context,
          'تەنها فۆرماتەکانی JPG, PNG, WEBP, GIF قبووڵ دەکرێن.',
        );
        return;
      }

      setState(() {
        _localImagePreviewBytes = bytes;
        _isUploadingImage = true;
      });

      final currentUrl = _imageUrlController.text.trim();
      final replaceableTempUrl =
          currentUrl.isNotEmpty && _sessionUploadedUrls.contains(currentUrl)
              ? currentUrl
              : null;

      final uploadedUrl = await _customerActions.uploadCustomerImage(
        bytes: bytes,
        fileName: rawName.isNotEmpty ? rawName : 'customer.jpg',
        previousUrl: replaceableTempUrl,
      );

      if (replaceableTempUrl != null && replaceableTempUrl != uploadedUrl) {
        _sessionUploadedUrls.remove(replaceableTempUrl);
      }
      _sessionUploadedUrls.add(uploadedUrl);

      if (!mounted) {
        if (!_didSaveSuccessfully && uploadedUrl != _initialImageUrl) {
          unawaited(_customerActions.deleteUnusedCustomerImage(uploadedUrl));
        }
        return;
      }
      setState(() {
        _imageUrlController.text = uploadedUrl;
        _localImagePreviewBytes = null;
        _isUploadingImage = false;
      });
      AppSnackbar.success(context, 'وێنەکە بە سەرکەوتوویی ئەپڵۆد کرا');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _localImagePreviewBytes = null;
        _isUploadingImage = false;
      });
      final message = e.toString().replaceFirst('Exception: ', '');
      AppSnackbar.error(context, message);
    }
  }

  Widget _buildImageUploadSection(ThemeData theme, bool isMobile) {
    final hasValidUrl = _isValidImageUrl(_imageUrlController.text);
    final hasPreview = _localImagePreviewBytes != null || hasValidUrl;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: theme.colorScheme.outlineVariant,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Stack(
            children: [
              InkWell(
                onTap: _isUploadingImage
                    ? null
                    : () => _pickAndUploadImage(ImageSource.gallery),
                borderRadius: BorderRadius.circular(14),
                child: Container(
                  width: isMobile ? 84 : 96,
                  height: isMobile ? 84 : 96,
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surfaceContainerHighest
                        .withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: theme.colorScheme.outline.withValues(alpha: 0.35),
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: _localImagePreviewBytes != null
                      ? Image.memory(
                          _localImagePreviewBytes!,
                          fit: BoxFit.cover,
                        )
                      : hasValidUrl
                          ? CachedNetworkImage(
                              imageUrl: _imageUrlController.text.trim(),
                              fit: BoxFit.cover,
                              errorWidget: (context, url, error) => const Icon(
                                Icons.image_not_supported_outlined,
                                color: Colors.grey,
                                size: 30,
                              ),
                            )
                          : Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  Icons.add_photo_alternate_outlined,
                                  color: theme.colorScheme.primary,
                                  size: 28,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  'وێنە',
                                  style: AppTextStyles.caption.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                ),
              ),
              if (_isUploadingImage)
                Positioned.fill(
                  child: Container(
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: const Center(
                      child: SizedBox(
                        width: 26,
                        height: 26,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.5,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
              if (hasPreview && !_isUploadingImage)
                Positioned(
                  top: 4,
                  left: 4,
                  child: Material(
                    color: Colors.black.withValues(alpha: 0.6),
                    shape: const CircleBorder(),
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: () {
                        final removedUrl = _imageUrlController.text.trim();
                        setState(() {
                          _imageUrlController.clear();
                          _localImagePreviewBytes = null;
                        });
                        if (removedUrl.isNotEmpty &&
                            _sessionUploadedUrls.remove(removedUrl) &&
                            removedUrl != _initialImageUrl) {
                          unawaited(
                            _customerActions.deleteUnusedCustomerImage(
                              removedUrl,
                            ),
                          );
                        }
                      },
                      child: const Padding(
                        padding: EdgeInsets.all(4),
                        child: Icon(
                          Icons.close,
                          size: 14,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilledButton.tonalIcon(
                      onPressed: _isUploadingImage
                          ? null
                          : () => _pickAndUploadImage(ImageSource.gallery),
                      icon: _isUploadingImage
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.upload_rounded, size: 18),
                      label: Text(
                        _isUploadingImage
                            ? 'ئەپڵۆد دەکرێت...'
                            : 'ئەپڵۆدکردنی وێنە',
                        style: const TextStyle(fontFamily: 'KJino'),
                      ),
                    ),
                    if (!kIsWeb)
                      OutlinedButton.icon(
                        onPressed: _isUploadingImage
                            ? null
                            : () => _pickAndUploadImage(ImageSource.camera),
                        icon: const Icon(Icons.camera_alt_outlined, size: 17),
                        label: const Text(
                          'کامێرا',
                          style: TextStyle(fontFamily: 'KJino'),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                AppTextField(
                  controller: _imageUrlController,
                  labelText: 'بەستەری وێنەی کڕیار (ئارەزوومەندانە)',
                  hintText: 'https://ik.imagekit.io/gardi/...',
                  prefixIcon: Icons.image_outlined,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _formatCurrency(num amount) {
    return Formatters.currency(amount);
  }

  Future<void> _submit() async {
    if (_isUploadingImage) return;
    if (!_formKey.currentState!.validate()) {
      return;
    }

    final currentUser = ref.read(authProvider).user;
    final canManagePortal = currentUser?.isAdmin ?? false;
    if (canManagePortal && _canLogin && _allowedCategoryIds.isEmpty) {
      AppSnackbar.show(
        context,
        message: 'تکایە لایەنی کەم کاتیگۆرییەک بۆ کڕیارەکە دیاری بکە',
        type: SnackbarType.warning,
      );
      return;
    }

    final isSalesmanUser = currentUser?.isSalesman ?? false;
    if (isSalesmanUser && _routeId == null) {
      setState(() {
        _routeError = 'ئەم خانەیە دەبێت پڕبکرێتەوە، تکایە گەڕەک / ڕاوت هەڵبژێرە';
      });
      _formKey.currentState?.validate();
      return;
    }

    setState(() {
      _isLoading = true;
      _nameError = null;
      _phoneError = null;
      _routeError = null;
      _loginCodeError = null;
    });

    try {
      final actions = ref.read(customerActionsProvider);
      final trimmedLoginCode = _loginCodeController.text.trim();
      Customer? createdCustomer;
      if (widget.customer == null) {
        final initialDebt = int.tryParse(_initialDebtController.text.trim());
        createdCustomer = await actions.addCustomer(
          name: _nameController.text.trim(),
          phone: _phoneController.text.trim().isEmpty
              ? null
              : _phoneController.text.trim(),
          customerName: _customerNameController.text.trim().isEmpty
              ? null
              : _customerNameController.text.trim(),
          address: _addressController.text.trim().isEmpty
              ? null
              : _addressController.text.trim(),
          imageUrl: _imageUrlController.text.trim().isEmpty
              ? null
              : _imageUrlController.text.trim(),
          routeId: _routeId,
          priceType: _priceType,
          initialDebt: initialDebt,
          latitude: _latitude,
          longitude: _longitude,
          canLogin: canManagePortal ? _canLogin : null,
          loginCode: canManagePortal && _canLogin ? trimmedLoginCode : null,
          allowedCategoryIds: canManagePortal
              ? (_canLogin ? _allowedCategoryIds : const [])
              : null,
        );
      } else {
        createdCustomer = await actions.updateCustomer(
          widget.customer!.id,
          name: _nameController.text.trim(),
          phone: _phoneController.text.trim().isEmpty
              ? null
              : _phoneController.text.trim(),
          customerName: _customerNameController.text.trim().isEmpty
              ? null
              : _customerNameController.text.trim(),
          address: _addressController.text.trim().isEmpty
              ? null
              : _addressController.text.trim(),
          imageUrl: _imageUrlController.text.trim().isEmpty
              ? null
              : _imageUrlController.text.trim(),
          routeId: _routeId,
          priceType: _priceType,
          latitude: _latitude,
          longitude: _longitude,
          canLogin: canManagePortal ? _canLogin : null,
          loginCode: canManagePortal && _canLogin ? trimmedLoginCode : null,
          allowedCategoryIds: canManagePortal
              ? (_canLogin ? _allowedCategoryIds : const [])
              : null,
        );
      }

      _didSaveSuccessfully = true;
      final finalImageUrl = _imageUrlController.text.trim();
      _sessionUploadedUrls.remove(finalImageUrl);
      if (_sessionUploadedUrls.isNotEmpty) {
        for (final tempUrl in _sessionUploadedUrls) {
          if (tempUrl != _initialImageUrl) {
            unawaited(_customerActions.deleteUnusedCustomerImage(tempUrl));
          }
        }
        _sessionUploadedUrls.clear();
      }

      if (mounted) {
        ref.invalidate(customerListProvider);
        ref.invalidate(filteredCustomerListProvider);
        if (widget.customer != null) {
          ref.invalidate(singleCustomerProvider(widget.customer!.id));
        }
        Navigator.pop(context, createdCustomer);
        AppSnackbar.show(
          context,
          message: widget.customer == null
              ? 'کڕیار بەسەرکەوتوویی زیادکرا'
              : 'زانیاری کڕیار نوێکرایەوە',
          type: SnackbarType.success,
        );
      }
    } catch (e) {
      final errStr = e.toString();
      final lowerErr = errStr.toLowerCase();
      final cleanErr = errStr.replaceAll('Exception:', '').trim();
      final isLoginCodeError = errStr.contains('login_code') ||
          lowerErr.contains('login code') ||
          errStr.contains('٤ ژمارە') ||
          errStr.contains('کۆدی چوونەژوورەوە');
      final isPhoneError = !isLoginCodeError &&
          (errStr.contains('پێشتر بەکارهاتووە') ||
              lowerErr.contains('phone') ||
              lowerErr.contains('taken') ||
              lowerErr.contains('unique'));
      final isRouteError = !isLoginCodeError &&
          !isPhoneError &&
          (lowerErr.contains('route') ||
              errStr.contains('گەڕەک') ||
              errStr.contains('ڕاوت'));
      final isNameError = !isLoginCodeError &&
          !isPhoneError &&
          !isRouteError &&
          (lowerErr.contains('name') ||
              errStr.contains('ناوی مارکێت') ||
              errStr.contains('ناوی کڕیار'));

      if (isLoginCodeError) {
        setState(() {
          _loginCodeError = lowerErr.contains('required')
              ? 'ئەم خانەیە دەبێت پڕبکرێتەوە، تکایە کۆدی ٤ ژمارەیی بنووسە'
              : cleanErr;
        });
        _formKey.currentState?.validate();
      } else if (isPhoneError) {
        setState(() {
          _phoneError = 'ئەم ژمارەی مۆبایلە پێشتر بەکارهاتووە';
        });
        _formKey.currentState?.validate();
      } else if (isRouteError) {
        setState(() {
          _routeError = lowerErr.contains('required')
              ? 'ئەم خانەیە دەبێت پڕبکرێتەوە، تکایە گەڕەک / ڕاوت هەڵبژێرە'
              : cleanErr;
        });
        _formKey.currentState?.validate();
      } else if (isNameError) {
        setState(() {
          _nameError = lowerErr.contains('required')
              ? 'ئەم خانەیە دەبێت پڕبکرێتەوە، تکایە ناوی مارکێت بنووسە'
              : cleanErr;
        });
        _formKey.currentState?.validate();
      }

      final isHandledRequired =
          isRouteError || isNameError || (isLoginCodeError && lowerErr.contains('required'));
      if (mounted && !isHandledRequired) {
        AppSnackbar.show(
          context,
          message: isLoginCodeError
              ? cleanErr
              : (isPhoneError
                    ? 'ئەم ژمارەی مۆبایلە پێشتر بەکارهاتووە، تکایە ژمارەیەکی تر بنووسە'
                    : 'کێشە لە پاشەکەوتکردن: $e'),
          type: SnackbarType.error,
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  Future<void> _submitPayment() async {
    if (!_paymentFormKey.currentState!.validate()) {
      return;
    }

    final amountText = _paymentAmountController.text.trim();
    final amount = int.tryParse(amountText);
    if (amount == null || amount <= 0) {
      AppSnackbar.show(
        context,
        message: 'تکایە بڕێکی دروست بنووسە',
        type: SnackbarType.warning,
      );
      return;
    }

    setState(() => _isPaying = true);

    try {
      final api = ref.read(apiClientProvider);
      final response = await api.client.post(
        '/payments',
        data: {
          'customer_id': widget.customer!.id,
          'amount': amount,
          'notes': _paymentNotesController.text.trim().isEmpty
              ? null
              : _paymentNotesController.text.trim(),
          'payment_method': 'CASH',
        },
      );

      if (response.statusCode == 201) {
        ref.invalidate(customerListProvider);
        if (widget.customer != null) {
          ref.invalidate(singleCustomerProvider(widget.customer!.id));
          ref.invalidate(customerDebtsReportProvider(_ledgerFilters));
        }
        if (mounted) {
          AppSnackbar.show(
            context,
            message: 'پارەدانەکە بە سەرکەوتوویی تۆمارکرا',
            type: SnackbarType.success,
          );
          Navigator.pop(context, true);
        }
      }
    } catch (e) {
      if (mounted) {
        AppSnackbar.show(
          context,
          message: 'کێشە لە نوێکردنەوەی قەرز: $e',
          type: SnackbarType.error,
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isPaying = false);
      }
    }
  }

  void _applyLedgerFilters() {
    setState(() {
      _ledgerFilters = {
        'customer_id': widget.customer!.id.toString(),
        if (_ledgerEntryType != null && _ledgerEntryType != 'ALL')
          'entry_type': _ledgerEntryType,
        if (_ledgerStartDate != null)
          'start_date': _ledgerStartDate!.toIso8601String().split('T').first,
        if (_ledgerEndDate != null)
          'end_date': _ledgerEndDate!.toIso8601String().split('T').first,
      };
    });
  }

  void _clearLedgerFilters() {
    setState(() {
      _ledgerEntryType = null;
      _ledgerStartDate = null;
      _ledgerEndDate = null;
      _ledgerFilters = {'customer_id': widget.customer!.id.toString()};
    });
  }

  Future<void> _selectLedgerDate(BuildContext context, bool isStart) async {
    final picked = await showDatePicker(
      context: context,
      initialDate: DateTime.now(),
      firstDate: DateTime(2020),
      lastDate: DateTime(2030),
    );
    if (picked != null) {
      setState(() {
        if (isStart) {
          _ledgerStartDate = picked;
        } else {
          _ledgerEndDate = picked;
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final screenWidth = MediaQuery.of(context).size.width;
    final bool isMobile = screenWidth < 600;
    final double keyboardHeight = MediaQuery.of(context).viewInsets.bottom;

    final currentUser = ref.watch(authProvider).user;
    if (!_isRouteInitialized && widget.customer == null && currentUser != null && currentUser.isSalesman) {
      final dashboardAsync = ref.watch(salesmanDashboardProvider);
      final todayRouteId = dashboardAsync.value?.todayRouteId;
      if (todayRouteId != null) {
        _routeId = todayRouteId;
        _isRouteInitialized = true;
      }
    }

    final childWidget = widget.customer == null
        ? _buildProfileForm(context, keyboardHeight)
        : DefaultTabController(
            length: 3,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text('بەڕێوەبردنی کڕیار', style: AppTextStyles.h2),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          icon: const Icon(
                            Icons.qr_code_2_rounded,
                            color: AppColors.primary,
                            size: 26,
                          ),
                          tooltip: 'کیو ئاڕ کۆدی کڕیار',
                          onPressed: () => CustomerQrDialog.show(
                            context,
                            widget.customer!,
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () => Navigator.pop(context),
                        ),
                      ],
                    ),
                  ],
                ),
                TabBar(
                  tabs: const [
                    Tab(text: 'زانیاری'),
                    Tab(text: 'پارەدان'),
                    Tab(text: 'مێژوو'),
                  ],
                  labelStyle: AppTextStyles.bodyBold,
                  unselectedLabelStyle: AppTextStyles.bodyMedium,
                  labelColor: theme.colorScheme.primary,
                ),
                const SizedBox(height: AppSpacing.md),
                Flexible(
                  child: SizedBox(
                    height: 420,
                    child: TabBarView(
                      children: [
                        Form(
                          key: _formKey,
                          child: SingleChildScrollView(
                            child: Padding(
                              padding: EdgeInsets.only(bottom: keyboardHeight),
                              child: _buildProfileFormFields(context),
                            ),
                          ),
                        ),
                        SingleChildScrollView(
                          child: Padding(
                            padding: EdgeInsets.only(bottom: keyboardHeight),
                            child: _buildDebtForm(context),
                          ),
                        ),
                        _buildLedgerHistory(context),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );

    return MediaQuery(
      data: MediaQuery.of(context).copyWith(
        viewInsets: MediaQuery.of(context).viewInsets.copyWith(bottom: 0),
      ),
      child: Dialog(
        backgroundColor: theme.colorScheme.surface,
        surfaceTintColor: Colors.transparent,
        insetPadding: EdgeInsets.symmetric(
          horizontal: isMobile ? 12 : 24,
          vertical: isMobile ? 16 : 24,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        child: SizedBox(
          width: isMobile ? double.infinity : 520,
          child: Padding(
            padding: EdgeInsets.all(isMobile ? 16 : 24),
            child: childWidget,
          ),
        ),
      ),
    );
  }

  Widget _buildProfileForm(BuildContext context, double keyboardHeight) {
    return Form(
      key: _formKey,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text('زیادکردنی کڕیاری نوێ', style: AppTextStyles.h2),
              IconButton(
                icon: const Icon(Icons.close),
                onPressed: () => Navigator.pop(context),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          Flexible(
            child: SingleChildScrollView(
              child: Padding(
                padding: EdgeInsets.only(bottom: keyboardHeight),
                child: _buildProfileFormFields(context),
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          SizedBox(
            width: double.infinity,
            child: AppButton(
              text: 'پاشەکەوت',
              isLoading: _isLoading,
              onPressed: _isUploadingImage ? null : _submit,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildProfileFormFields(BuildContext context) {
    final currentUser = ref.watch(authProvider).user;
    final isSalesman = currentUser?.isSalesman ?? false;
    final isEditing = widget.customer != null;
    final hideFields = isSalesman && isEditing;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
          const SizedBox(height: AppSpacing.sm),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: AppTextField(
                  controller: _nameController,
                  labelText: 'ناوی مارکێت',
                  hintText: 'نموونە: مارکێتی بێستون',
                  prefixIcon: Icons.store_outlined,
                  errorText: _nameError,
                  borderRadius: const BorderRadius.only(
                    topRight: Radius.circular(24),
                    bottomRight: Radius.circular(24),
                  ),
                  onChanged: (_) {
                    if (_nameError != null) {
                      setState(() => _nameError = null);
                    }
                  },
                  validator: (value) {
                    if (_nameError != null) {
                      return _nameError;
                    }
                    if (value == null || value.trim().isEmpty) {
                      return 'ئەم خانەیە دەبێت پڕبکرێتەوە، تکایە ناوی مارکێت بنووسە';
                    }
                    return null;
                  },
                ),
              ),
              Expanded(
                child: AppTextField(
                  controller: _customerNameController,
                  labelText: 'ناوی کڕیار',
                  hintText: 'نموونە: کاک هێمن',
                  prefixIcon: Icons.person_outline,
                  borderRadius: const BorderRadius.only(
                    topLeft: Radius.circular(24),
                    bottomLeft: Radius.circular(24),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          AppTextField(
            controller: _phoneController,
            labelText: 'ژمارەی مۆبایل',
            hintText: '0750 ...',
            prefixIcon: Icons.phone_outlined,
            keyboardType: TextInputType.phone,
            errorText: _phoneError,
            onChanged: (val) {
              if (_phoneError != null) {
                setState(() {
                  _phoneError = null;
                });
              }
            },
            validator: (val) {
              if (_phoneError != null) {
                return _phoneError;
              }
              return null;
            },
          ),
          const SizedBox(height: AppSpacing.md),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: AppTextField(
                  controller: _addressController,
                  labelText: 'ناونیشان / شوێن',
                  hintText: 'هەولێر، گەڕەکی ڕزگاری...',
                  prefixIcon: Icons.location_on_outlined,
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: _latitude != null
                      ? Colors.green.shade50
                      : Colors.blue.shade50,
                  foregroundColor: _latitude != null
                      ? Colors.green
                      : Colors.blue,
                  shadowColor: Colors.transparent,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                    side: BorderSide(
                      color: _latitude != null
                          ? Colors.green.shade300
                          : Colors.blue.shade300,
                    ),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 16,
                  ),
                ),
                onPressed: () async {
                  final LatLng? initialLoc =
                      _latitude != null && _longitude != null
                      ? LatLng(_latitude!, _longitude!)
                      : null;
                  final result = await showDialog<LatLng>(
                    context: context,
                    barrierDismissible: false,
                    builder: (context) =>
                        MapPickerDialog(initialLocation: initialLoc),
                  );
                  if (result != null) {
                    setState(() {
                      _latitude = result.latitude;
                      _longitude = result.longitude;
                    });
                  }
                },
                icon: const Icon(Icons.map_outlined),
                label: Text(
                  _latitude != null ? 'دیاریکراوە' : 'دیاریکردن',
                  style: const TextStyle(fontFamily: 'KJino'),
                ),
              ),
            ],
          ),
          if (_latitude != null && _longitude != null) ...[
            const SizedBox(height: AppSpacing.xs),
            Padding(
              padding: const EdgeInsets.only(left: 4),
              child: Row(
                children: [
                  Icon(
                    Icons.check_circle_outline,
                    color: Colors.green.shade600,
                    size: 16,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    'پۆتانەکان: ${_latitude!.toStringAsFixed(5)}, ${_longitude!.toStringAsFixed(5)}',
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.green.shade700,
                      fontFamily: 'KJino',
                    ),
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: () {
                      setState(() {
                        _latitude = null;
                        _longitude = null;
                      });
                    },
                    style: TextButton.styleFrom(
                      padding: EdgeInsets.zero,
                      minimumSize: const Size(0, 0),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      foregroundColor: Colors.red,
                    ),
                    child: const Text(
                      'سڕینەوە',
                      style: TextStyle(fontSize: 12, fontFamily: 'KJino'),
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (!hideFields) ...[
            if (currentUser?.isAdmin ?? false) ...[
              const SizedBox(height: AppSpacing.md),
              _buildImageUploadSection(
                Theme.of(context),
                MediaQuery.of(context).size.width < 600,
              ),
            ],
            const SizedBox(height: AppSpacing.md),
            DropdownButtonFormField<String>(
              initialValue: _priceType,
              decoration: const InputDecoration(
                labelText: 'جۆری نرخ',
                border: OutlineInputBorder(),
                contentPadding: EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 12,
                ),
                prefixIcon: Icon(Icons.sell_outlined),
              ),
              items: const [
                DropdownMenuItem(
                  value: 'N1',
                  child: Text('نرخی یەکەم (N1 - تاک)'),
                ),
                DropdownMenuItem(
                  value: 'N2',
                  child: Text('نرخی دووەم (N2 - کۆ)'),
                ),
                DropdownMenuItem(
                  value: 'N3',
                  child: Text('نرخی سێیەم (N3 - تایبەت)'),
                ),
              ],
              onChanged: (val) {
                if (val != null) {
                  setState(() => _priceType = val);
                }
              },
            ),
            const SizedBox(height: AppSpacing.md),
            ref
                .watch(routeListProvider)
                .when(
                  data: (routes) {
                    final currentUser = ref.watch(authProvider).user;
                    final isSalesmanUser = currentUser?.isSalesman ?? false;
                    final filteredRoutes = currentUser != null && !currentUser.isAdmin
                        ? routes.where((r) => r.salesmen.any((s) => s.salesmanId == currentUser.id)).toList()
                        : routes;
                    final effectiveRouteId =
                        _routeId != null && filteredRoutes.any((r) => r.id == _routeId)
                            ? _routeId
                            : null;
                    final dangerColor = AppColors.getAdaptiveColor(
                      context,
                      AppColors.danger,
                    );
                    final theme = Theme.of(context);

                    return DropdownButtonFormField<int?>(
                      key: ValueKey(effectiveRouteId),
                      initialValue: effectiveRouteId,
                      autovalidateMode: AutovalidateMode.onUserInteraction,
                      decoration: InputDecoration(
                        labelText: 'گەڕەک / ڕاوت',
                        border: const OutlineInputBorder(),
                        enabledBorder: OutlineInputBorder(
                          borderSide: BorderSide(
                            color: theme.colorScheme.outline.withValues(alpha: 0.6),
                            width: 1,
                          ),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderSide: BorderSide(
                            color: theme.colorScheme.primary,
                            width: 1.5,
                          ),
                        ),
                        errorBorder: OutlineInputBorder(
                          borderSide: BorderSide(color: dangerColor, width: 1.5),
                        ),
                        focusedErrorBorder: OutlineInputBorder(
                          borderSide: BorderSide(color: dangerColor, width: 2),
                        ),
                        errorStyle: AppTextStyles.caption.copyWith(
                          color: dangerColor,
                          fontWeight: FontWeight.w600,
                        ),
                        errorMaxLines: 2,
                        errorText: _routeError,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 12,
                        ),
                        prefixIcon: Icon(
                          Icons.alt_route,
                          color: _routeError != null ? dangerColor : null,
                        ),
                      ),
                      items: [
                        const DropdownMenuItem<int?>(
                          value: null,
                          child: Text('گەڕەک دیاری نەکراوە'),
                        ),
                        ...filteredRoutes.map(
                          (route) => DropdownMenuItem<int?>(
                            value: route.id,
                            child: Text(route.name),
                          ),
                        ),
                      ],
                      validator: (val) {
                        if (_routeError != null) {
                          return _routeError;
                        }
                        if (isSalesmanUser && val == null) {
                          return 'ئەم خانەیە دەبێت پڕبکرێتەوە، تکایە گەڕەک / ڕاوت هەڵبژێرە';
                        }
                        return null;
                      },
                      onChanged: (val) {
                        setState(() {
                          _routeId = val;
                          _isRouteInitialized = true;
                          _routeError = null;
                        });
                      },
                    );
                  },
                  loading: () => const Center(
                    child: SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                  error: (err, _) => Text(
                    'کێشە لە بارکردنی ڕاوتەکان: $err',
                    style: const TextStyle(
                      color: Colors.red,
                      fontFamily: 'KJino',
                    ),
                  ),
                ),
          ],
          if (widget.customer == null && (currentUser?.isAdmin ?? false)) ...[
            const SizedBox(height: AppSpacing.md),
            AppTextField(
              controller: _initialDebtController,
              labelText: 'قەرزی پێشینە / قەرزی سەرەتا (د.ع)',
              hintText: '0',
              prefixIcon: Icons.account_balance_wallet_outlined,
              keyboardType: TextInputType.number,
            ),
          ],
          if (currentUser?.isAdmin ?? false) ...[
            const SizedBox(height: AppSpacing.md),
            Container(
              padding: const EdgeInsets.all(AppSpacing.sm),
              decoration: BoxDecoration(
                color: Theme.of(context)
                    .colorScheme
                    .surfaceContainerHighest
                    .withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: _canLogin
                      ? AppColors.primary.withValues(alpha: 0.5)
                      : Theme.of(context).colorScheme.outlineVariant,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SwitchListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    title: const Text(
                      'چوونەژوورەوەی کڕیار بۆ کڕینی خۆکار',
                      style: AppTextStyles.bodyBold,
                    ),
                    subtitle: Text(
                      'کڕیار دەتوانێت بە کۆدی ٤ ژمارەیی یان QR داخڵ ببێت و خۆی داواکاری بنێرێت',
                      style: AppTextStyles.caption,
                    ),
                    value: _canLogin,
                    onChanged: (val) {
                      setState(() {
                        _canLogin = val;
                        _loginCodeError = null;
                      });
                    },
                  ),
                  if (_canLogin) ...[
                    const SizedBox(height: AppSpacing.sm),
                    AppTextField(
                      controller: _loginCodeController,
                      labelText: 'کۆدی چوونەژوورەوە (٤ ژمارە)',
                      hintText: 'نموونە: 1234',
                      prefixIcon: Icons.pin_outlined,
                      keyboardType: TextInputType.number,
                      errorText: _loginCodeError,
                      onChanged: (val) {
                        final digitsOnly = val.replaceAll(RegExp(r'[^0-9]'), '');
                        final clamped = digitsOnly.length > 4
                            ? digitsOnly.substring(0, 4)
                            : digitsOnly;
                        if (clamped != val) {
                          _loginCodeController.value = TextEditingValue(
                            text: clamped,
                            selection: TextSelection.collapsed(
                              offset: clamped.length,
                            ),
                          );
                        }
                        if (_loginCodeError != null) {
                          setState(() => _loginCodeError = null);
                        }
                      },
                      validator: (val) {
                        if (!_canLogin) return null;
                        if (_loginCodeError != null) return _loginCodeError;
                        final code = val?.trim() ?? '';
                        if (!RegExp(r'^\d{4}$').hasMatch(code)) {
                          return 'تکایە کۆدێکی ٤ ژمارەیی دروست بنووسە (نموونە: 1234)';
                        }
                        return null;
                      },
                    ),
                    const SizedBox(height: AppSpacing.md),
                    ref.watch(categoriesListProvider).when(
                          data: (categories) {
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Text(
                                      'کاتیگۆرییە ڕێگەپێدراوەکان (${_allowedCategoryIds.length})',
                                      style: AppTextStyles.bodyBold,
                                    ),
                                    Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        TextButton(
                                          onPressed: () {
                                            setState(() {
                                              _allowedCategoryIds = categories
                                                  .map((c) => c.id)
                                                  .toList();
                                            });
                                          },
                                          child: const Text('هەموو'),
                                        ),
                                        TextButton(
                                          onPressed: () {
                                            setState(() {
                                              _allowedCategoryIds.clear();
                                            });
                                          },
                                          child: const Text(
                                            'پاککردنەوە',
                                            style: TextStyle(
                                              color: AppColors.danger,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                                if (categories.isEmpty)
                                  const Padding(
                                    padding: EdgeInsets.symmetric(vertical: 8),
                                    child: Text(
                                      'هیچ کاتیگۆرییەک بەردەست نییە',
                                      style: AppTextStyles.caption,
                                    ),
                                  )
                                else
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 6,
                                    children: categories.map((cat) {
                                      final isSelected =
                                          _allowedCategoryIds.contains(cat.id);
                                      return FilterChip(
                                        label: Text(cat.name),
                                        selected: isSelected,
                                        selectedColor: AppColors.primary
                                            .withValues(alpha: 0.16),
                                        checkmarkColor: AppColors.primary,
                                        onSelected: (selected) {
                                          setState(() {
                                            if (selected) {
                                              if (!_allowedCategoryIds
                                                  .contains(cat.id)) {
                                                _allowedCategoryIds.add(cat.id);
                                              }
                                            } else {
                                              _allowedCategoryIds
                                                  .remove(cat.id);
                                            }
                                          });
                                        },
                                      );
                                    }).toList(),
                                  ),
                              ],
                            );
                          },
                          loading: () => const Center(
                            child: Padding(
                              padding: EdgeInsets.all(8.0),
                              child: SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                            ),
                          ),
                          error: (err, _) => Text(
                            'هەڵە لە هێنانی کاتیگۆرییەکان: $err',
                            style: const TextStyle(
                              color: AppColors.danger,
                              fontSize: 12,
                            ),
                          ),
                        ),
                  ],
                ],
              ),
            ),
          ],
          if (widget.customer != null) ...[
            const SizedBox(height: AppSpacing.md),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              onPressed: () => CustomerQrDialog.show(context, widget.customer!),
              icon: const Icon(Icons.qr_code_2_rounded, size: 22),
              label: const Text(
                'پیشاندان و چاپکردنی کیو ئاڕ کۆد (QR)',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            SizedBox(
              width: double.infinity,
              child: AppButton(
                text: 'پاشەکەوتکردنی گۆڕانکارییەکان',
                isLoading: _isLoading,
                onPressed: _isUploadingImage ? null : _submit,
              ),
            ),
          ],
        ],
      );
  }

  Widget _buildDebtForm(BuildContext context) {
    return Form(
      key: _paymentFormKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppCard(
            color: AppColors.danger.withValues(alpha: 0.08),
            child: Column(
              children: [
                const Text(
                  'بڕی قەرزی ئێستای کڕیار',
                  style: AppTextStyles.caption,
                ),
                const SizedBox(height: 4),
                Text(
                  _formatCurrency(widget.customer?.balance ?? 0),
                  style: AppTextStyles.priceLarge.copyWith(
                    color: AppColors.danger,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          const Text('تۆمارکردنی پارەدان', style: AppTextStyles.bodyBold),
          const SizedBox(height: AppSpacing.sm),
          AppTextField(
            controller: _paymentAmountController,
            labelText: 'بڕی پارە',
            hintText: 'نموونە: 150000',
            keyboardType: TextInputType.number,
            validator: (value) {
              if (value == null || value.trim().isEmpty) {
                return 'تکایە بڕی پارەی دراو بنووسە';
              }
              if (int.tryParse(value) == null) {
                return 'تکایە تەنها ژمارە بنووسە';
              }
              return null;
            },
          ),
          const SizedBox(height: AppSpacing.md),
          AppTextField(
            controller: _paymentNotesController,
            labelText: 'تێبینی پارەدان',
            hintText: 'تێبینی بنووسە لێرە ...',
          ),
          const SizedBox(height: AppSpacing.lg),
          AppButton(
            text: 'تۆمارکردنی پارەدان',
            isLoading: _isPaying,
            onPressed: _submitPayment,
          ),
        ],
      ),
    );
  }

  Widget _buildLedgerHistory(BuildContext context) {
    if (widget.customer == null) {
      return const SizedBox.shrink();
    }

    final ledgerAsync = ref.watch(customerLedgerProvider(_ledgerFilters));

    return Column(
      children: [
        const SizedBox(height: AppSpacing.md),
        // Filter UI
        Container(
          padding: const EdgeInsets.all(AppSpacing.sm),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerHighest
                .withValues(alpha: 0.3),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<String?>(
                      initialValue: _ledgerEntryType,
                      decoration: const InputDecoration(
                        labelText: 'جۆری جوڵە',
                        border: OutlineInputBorder(),
                        contentPadding: EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 12,
                        ),
                      ),
                      items: const [
                        DropdownMenuItem(value: 'ALL', child: Text('گشتی')),
                        DropdownMenuItem(
                          value: 'PAYMENT',
                          child: Text('پارەدان'),
                        ),
                        DropdownMenuItem(value: 'SALE', child: Text('فرۆشتن')),
                        DropdownMenuItem(
                          value: 'RETURN',
                          child: Text('گەڕانەوە'),
                        ),
                        DropdownMenuItem(
                          value: 'ADJUSTMENT',
                          child: Text('ڕاستکردنەوە'),
                        ),
                      ],
                      onChanged: (val) =>
                          setState(() => _ledgerEntryType = val),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: InkWell(
                      onTap: () => _selectLedgerDate(context, true),
                      child: InputDecorator(
                        decoration: const InputDecoration(
                          labelText: 'لە بەرواری',
                          border: OutlineInputBorder(),
                          contentPadding: EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 12,
                          ),
                        ),
                        child: Text(
                          _ledgerStartDate != null
                              ? _ledgerStartDate!
                                    .toIso8601String()
                                    .split('T')
                                    .first
                              : 'دیارینەکراوە',
                          style: AppTextStyles.caption,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: InkWell(
                      onTap: () => _selectLedgerDate(context, false),
                      child: InputDecorator(
                        decoration: const InputDecoration(
                          labelText: 'تا بەرواری',
                          border: OutlineInputBorder(),
                          contentPadding: EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 12,
                          ),
                        ),
                        child: Text(
                          _ledgerEndDate != null
                              ? _ledgerEndDate!
                                    .toIso8601String()
                                    .split('T')
                                    .first
                              : 'دیارینەکراوە',
                          style: AppTextStyles.caption,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  TextButton(
                    onPressed: _clearLedgerFilters,
                    child: const Text(
                      'پاککردنەوە',
                      style: TextStyle(color: AppColors.danger),
                    ),
                  ),
                  SizedBox(
                    width: 120,
                    child: AppButton(
                      text: 'فلتەر',
                      onPressed: _applyLedgerFilters,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        Expanded(
          child: ledgerAsync.when(
            data: (ledgerList) {
              if (ledgerList.isEmpty) {
                return const Center(child: Text('هیچ مێژوویەک نییە'));
              }
              return ListView.separated(
                itemCount: ledgerList.length,
                separatorBuilder: (context, index) => const Divider(),
                itemBuilder: (context, index) {
                  final entry = ledgerList[index];
                  final isCredit = entry.type == 'credit';
                  final amountColor = isCredit
                      ? AppColors.success
                      : AppColors.danger;

                  String entryTypeLabel = entry.entryType;
                  if (entryTypeLabel == 'PAYMENT') {
                    entryTypeLabel = 'پارەدان';
                  } else if (entryTypeLabel == 'SALE') {
                    entryTypeLabel = 'فرۆشتن';
                  } else if (entryTypeLabel == 'RETURN') {
                    entryTypeLabel = 'گەڕانەوە';
                  } else if (entryTypeLabel == 'ADJUSTMENT') {
                    entryTypeLabel = 'ڕاستکردنەوە/قەرزی سەرەتا';
                  }

                  return ListTile(
                    title: Text(
                      entry.description ?? entryTypeLabel,
                      style: AppTextStyles.bodyBold,
                    ),
                    subtitle: Text(
                      '${entry.createdAt?.split('T').first ?? ''} • $entryTypeLabel',
                      style: AppTextStyles.caption,
                    ),
                    trailing: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          '${isCredit ? '+' : '-'}${_formatCurrency(entry.amount)}',
                          style: AppTextStyles.bodyBold.copyWith(
                            color: amountColor,
                          ),
                          textDirection: TextDirection.ltr,
                        ),
                        Text(
                          'قەرز: ${_formatCurrency(entry.balanceAfter)}',
                          style: AppTextStyles.caption,
                          textDirection: TextDirection.ltr,
                        ),
                      ],
                    ),
                  );
                },
              );
            },
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, st) => Center(child: Text('کێشە هەیە: $e')),
          ),
        ),
      ],
    );
  }
}
